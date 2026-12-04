// main.xm — MLBB IL2CPP ESP overlay (iOS / Theos / ImGui / Metal) — poll-based, no code hooks
// Non-jailbroken sideload blocks inline code patching, so we CALL the il2cpp runtime (via dlsym)
// and Unity methods directly instead of hooking. Offsets from mlbb_dump.json (module UnityFramework).

#import <substrate.h>
#import <mach-o/dyld.h>
#import <mach/mach.h>
#import <dlfcn.h>
#import <UIKit/UIKit.h>
#import <Metal/Metal.h>
#import <MetalKit/MetalKit.h>
#import <QuartzCore/QuartzCore.h>
#import <AdSupport/AdSupport.h>
#import <Security/Security.h>
#import <vector>
#import <cmath>
#import <cstdint>
#import <cstdio>
#import <cstring>
#import "imgui.h"
#import "imgui_impl_metal.h"

// ───────────────────────────── offsets (REAL, from dump) ─────────────────────────────
namespace off {
    static const char* IL2CPP_IMAGE = "UnityFramework";

    static const uintptr_t CAM_W2S1_RVA     = 0x22de44c; // Camera::WorldToScreenPoint(Vector3)
    static const uintptr_t CAM_GET_MAIN_RVA = 0x22de668; // Camera::get_main()
    static const uintptr_t SE_GETHP_RVA     = 0x16b7818; // ShowEntity::GetHP(this) -> int
    static const uintptr_t SE_GETPOS_RVA    = 0x16b849c; // ShowEntity::get_Position(this) -> Vector3 (world)

    static const uintptr_t BM_SHOWPLAYERS  = 0x78; // BattleManager.m_ShowPlayers  List<ShowEntity>
    static const uintptr_t BM_SHOWMONSTERS = 0x80; // BattleManager.m_ShowMonsters List<ShowEntity>

    static const uintptr_t LIST_ITEMS = 0x10; // List._items (T[])
    static const uintptr_t LIST_SIZE  = 0x18; // List._size (int)
    static const uintptr_t ARR_DATA   = 0x20; // first element of Il2CppArray

    static const uintptr_t F_ISPLAYER = 0x93;  // ShowEntity.IsPlayer (bool) -> hero
    static const uintptr_t F_CAMP     = 0xd8;  // ShowEntity.m_EntityCampType (int enum)
    static const uintptr_t F_SELF     = 0x250; // ShowEntity.m_bSelf (bool)
    static const uintptr_t F_DEADANIM = 0x291; // ShowEntity.m_bDeadAnima (bool)
}

// ───────────────────────────── settings ─────────────────────────────
struct Settings {
    bool  enabled    = true;
    bool  boxes      = true;
    bool  showHp     = true;
    bool  snaplines  = false;
    bool  showAllies = false;
    bool  radar      = true;
    bool  debug      = false;
    float height     = 1.8f;
    float widthFac   = 0.40f;
    float radarRange = 60.0f;   // world units shown from center to edge
    float enemyCol[4]= {1.00f, 0.23f, 0.23f, 1.0f};
    float allyCol[4] = {0.30f, 0.75f, 1.00f, 1.0f};
    float lineCol[4] = {1.00f, 0.80f, 0.20f, 1.0f};
};
static Settings g_cfg;
static bool g_menuOpen = false;

// ───────────────────────────── types ─────────────────────────────
struct Vector3 { float x, y, z; };

// ───────────────────────────── safe reads ─────────────────────────────
static inline bool valid_ptr(uintptr_t p) {
    if (p < 0x1000 || (p & 0x7)) return false;
    vm_size_t sz = sizeof(void*);
    char tmp[sizeof(void*)];
    return vm_read_overwrite(mach_task_self(), (vm_address_t)p, sz,
                             (vm_address_t)tmp, &sz) == KERN_SUCCESS;
}
template <typename T>
static inline T read(uintptr_t addr) {
    T v{};
    if (!valid_ptr(addr)) return v;
    memcpy(&v, (void*)addr, sizeof(T));
    return v;
}

// ───────────────────────────── image base + resolver ─────────────────────────────
static uintptr_t g_imageBase = 0;
static uintptr_t image_base(const char* name) {
    for (uint32_t i = 0; i < _dyld_image_count(); ++i) {
        const char* n = _dyld_get_image_name(i);
        if (n && strstr(n, name)) return (uintptr_t)_dyld_get_image_header(i);
    }
    return 0;
}
template <typename Fn>
static Fn resolve(uintptr_t rva) {
    if (!g_imageBase) g_imageBase = image_base(off::IL2CPP_IMAGE);
    return (g_imageBase && rva) ? (Fn)(g_imageBase + rva) : (Fn)nullptr;
}

// ───────────────────────────── il2cpp runtime API (dlsym) ─────────────────────────────
typedef void*  (*il2cpp_domain_get_t)(void);
typedef void*  (*il2cpp_thread_attach_t)(void*);
typedef void** (*il2cpp_domain_get_assemblies_t)(void*, size_t*);
typedef void*  (*il2cpp_assembly_get_image_t)(void*);
typedef void*  (*il2cpp_class_from_name_t)(void*, const char*, const char*);
typedef void*  (*il2cpp_class_get_field_from_name_t)(void*, const char*);
typedef void   (*il2cpp_field_static_get_value_t)(void*, void*);

static il2cpp_domain_get_t                 p_domain_get;
static il2cpp_thread_attach_t              p_thread_attach;
static il2cpp_domain_get_assemblies_t      p_get_assemblies;
static il2cpp_assembly_get_image_t         p_assembly_get_image;
static il2cpp_class_from_name_t            p_class_from_name;
static il2cpp_class_get_field_from_name_t  p_class_get_field_from_name;
static il2cpp_field_static_get_value_t     p_field_static_get_value;
static bool g_il2cppReady = false;

static inline void* dl(const char* s) { return dlsym(RTLD_DEFAULT, s); }
static void il2cpp_init() {
    p_domain_get                = (il2cpp_domain_get_t)                dl("il2cpp_domain_get");
    p_thread_attach             = (il2cpp_thread_attach_t)             dl("il2cpp_thread_attach");
    p_get_assemblies            = (il2cpp_domain_get_assemblies_t)     dl("il2cpp_domain_get_assemblies");
    p_assembly_get_image        = (il2cpp_assembly_get_image_t)        dl("il2cpp_assembly_get_image");
    p_class_from_name           = (il2cpp_class_from_name_t)           dl("il2cpp_class_from_name");
    p_class_get_field_from_name = (il2cpp_class_get_field_from_name_t) dl("il2cpp_class_get_field_from_name");
    p_field_static_get_value    = (il2cpp_field_static_get_value_t)    dl("il2cpp_field_static_get_value");
    g_il2cppReady = p_domain_get && p_get_assemblies && p_assembly_get_image &&
                    p_class_from_name && p_class_get_field_from_name && p_field_static_get_value;
}
static void* find_class(const char* ns, const char* name) {
    if (!g_il2cppReady) return nullptr;
    void* dom = p_domain_get();
    if (!dom) return nullptr;
    static bool attached = false;
    if (!attached && p_thread_attach) { p_thread_attach(dom); attached = true; }
    size_t n = 0;
    void** as = p_get_assemblies(dom, &n);
    if (!as) return nullptr;
    for (size_t i = 0; i < n; ++i) {
        void* img = p_assembly_get_image(as[i]);
        if (!img) continue;
        void* k = p_class_from_name(img, ns, name);
        if (k) return k;
    }
    return nullptr;
}
static void* battle_manager() {
    static void* field = nullptr;
    static bool  tried = false;
    if (!tried) {
        tried = true;
        void* k = find_class("", "BattleManager");
        if (k) field = p_class_get_field_from_name(k, "Instance");
    }
    if (!field) return nullptr;
    void* inst = nullptr;
    p_field_static_get_value(field, &inst);
    return inst;
}

// ───────────────────────────── camera + projection (direct calls) ─────────────────────────────
typedef void*   (*GetMain_t)();
typedef Vector3 (*W2S1_t)(void* cam, Vector3 w);

static void* get_camera() {
    static GetMain_t f = resolve<GetMain_t>(off::CAM_GET_MAIN_RVA);
    return f ? f() : nullptr;
}
static bool world_to_screen(void* cam, Vector3 world, float& sx, float& sy, float* zOut = nullptr) {
    static W2S1_t f = resolve<W2S1_t>(off::CAM_W2S1_RVA);
    if (!cam || !f) return false;
    Vector3 s = f(cam, world);
    if (zOut) *zOut = s.z;
    if (s.z <= 0.0f) return false;                 // behind camera
    ImGuiIO& io = ImGui::GetIO();
    float scale = io.DisplayFramebufferScale.x > 0 ? io.DisplayFramebufferScale.x : 1.0f;
    sx = s.x / scale;                              // Unity returns pixels -> ImGui points
    sy = io.DisplaySize.y - s.y / scale;           // flip bottom-left -> top-left
    return true;
}

// ───────────────────────────── entity accessors ─────────────────────────────
typedef Vector3 (*GetPos_t)(void*);
typedef int32_t (*GetHp_t)(void*);
static Vector3 ent_pos(uintptr_t e)  { static GetPos_t f = resolve<GetPos_t>(off::SE_GETPOS_RVA); return f ? f((void*)e) : Vector3{}; }
static int32_t ent_hp(uintptr_t e)   { static GetHp_t  f = resolve<GetHp_t>(off::SE_GETHP_RVA);  return f ? f((void*)e) : 0; }
static bool    ent_self(uintptr_t e)  { return read<uint8_t>(e + off::F_SELF) != 0; }
static bool    ent_player(uintptr_t e){ return read<uint8_t>(e + off::F_ISPLAYER) != 0; }
static int32_t ent_camp(uintptr_t e)  { return read<int32_t>(e + off::F_CAMP); }
static bool    ent_dead(uintptr_t e)  { return read<uint8_t>(e + off::F_DEADANIM) != 0; }

// ───────────────────────────── per-frame entity rebuild (heroes only) ─────────────────────────────
static const int CAMP_NONE = -999999;
static std::vector<void*> g_entities;   // player/hero ShowEntity only
static void*   g_bmCached = nullptr;
static int     g_localCamp = CAMP_NONE;
static Vector3 g_selfPos{};
static bool    g_haveSelf = false;

static void add_list(uintptr_t listPtr) {
    if (!valid_ptr(listPtr)) return;
    uintptr_t items = read<uintptr_t>(listPtr + off::LIST_ITEMS);
    int32_t   size  = read<int32_t>(listPtr + off::LIST_SIZE);
    if (!valid_ptr(items) || size <= 0 || size > 1024) return;
    for (int i = 0; i < size; ++i) {
        uintptr_t e = read<uintptr_t>(items + off::ARR_DATA + (uintptr_t)i * 8);
        if (!valid_ptr(e) || !ent_player(e)) continue;        // heroes only
        bool dup = false;
        for (void* x : g_entities) if ((uintptr_t)x == e) { dup = true; break; }
        if (dup) continue;
        if (ent_self(e)) { g_localCamp = ent_camp(e); g_selfPos = ent_pos(e); g_haveSelf = true; }
        g_entities.push_back((void*)e);
    }
}
static void refresh_entities() {
    g_entities.clear();
    g_localCamp = CAMP_NONE; g_haveSelf = false;
    uintptr_t bm = (uintptr_t)battle_manager();
    g_bmCached = (void*)bm;
    if (!bm) return;
    add_list(read<uintptr_t>(bm + off::BM_SHOWPLAYERS));
    add_list(read<uintptr_t>(bm + off::BM_SHOWMONSTERS));
}

enum Rel { REL_SELF, REL_ALLY, REL_ENEMY };
static Rel rel_of(uintptr_t e) {
    if (ent_self(e)) return REL_SELF;
    if (g_localCamp != CAMP_NONE && ent_camp(e) == g_localCamp) return REL_ALLY;
    return REL_ENEMY;
}

// ───────────────────────────── device identity spoof + session wipe ─────────────────────────────
static NSString* g_spoofIDFV = nil;
static NSString* g_spoofIDFA = nil;
static bool      g_confirmReset = false;

static NSString* spoof_path() {
    NSString* lib = [NSSearchPathForDirectoriesInDomains(NSLibraryDirectory, NSUserDomainMask, YES) firstObject];
    return [lib stringByAppendingPathComponent:@"mlbbesp_devid.plist"];
}
static void spoof_save() { [@{ @"idfv": g_spoofIDFV ?: @"", @"idfa": g_spoofIDFA ?: @"" } writeToFile:spoof_path() atomically:YES]; }
static void spoof_regen() { g_spoofIDFV = [[NSUUID UUID] UUIDString]; g_spoofIDFA = [[NSUUID UUID] UUIDString]; spoof_save(); }
static void spoof_load() {
    NSDictionary* d = [NSDictionary dictionaryWithContentsOfFile:spoof_path()];
    g_spoofIDFV = [d[@"idfv"] length] ? d[@"idfv"] : nil;
    g_spoofIDFA = [d[@"idfa"] length] ? d[@"idfa"] : nil;
    if (!g_spoofIDFV || !g_spoofIDFA) spoof_regen();
}
%hook UIDevice
- (NSUUID*)identifierForVendor { if (g_spoofIDFV.length) return [[NSUUID alloc] initWithUUIDString:g_spoofIDFV]; return %orig; }
%end
%hook ASIdentifierManager
- (NSUUID*)advertisingIdentifier { if (g_spoofIDFA.length) return [[NSUUID alloc] initWithUUIDString:g_spoofIDFA]; return %orig; }
%end
static void wipe_keychain() {
    NSArray* classes = @[ (__bridge id)kSecClassGenericPassword, (__bridge id)kSecClassInternetPassword,
                          (__bridge id)kSecClassCertificate, (__bridge id)kSecClassKey, (__bridge id)kSecClassIdentity ];
    for (id c in classes) SecItemDelete((__bridge CFDictionaryRef)@{ (__bridge id)kSecClass: c });
}
static void wipe_cookies() {
    NSHTTPCookieStorage* s = [NSHTTPCookieStorage sharedHTTPCookieStorage];
    for (NSHTTPCookie* ck in [s.cookies copy]) [s deleteCookie:ck];
}
static void reset_account() {
    spoof_regen(); wipe_keychain(); wipe_cookies();
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ exit(0); });
}

// ───────────────────────────── interactive hit rects ─────────────────────────────
static std::vector<ImVec4> g_hitRects;
static void register_window_rect() { ImVec2 p = ImGui::GetWindowPos(), s = ImGui::GetWindowSize(); g_hitRects.push_back(ImVec4(p.x, p.y, s.x, s.y)); }
static bool point_in_ui(float x, float y) {
    for (const ImVec4& r : g_hitRects)
        if (x >= r.x && x <= r.x + r.z && y >= r.y && y <= r.y + r.w) return true;
    return false;
}

// ───────────────────────────── style ─────────────────────────────
static void apply_style() {
    ImGuiStyle& s = ImGui::GetStyle();
    ImGui::StyleColorsDark();
    s.WindowRounding = 10; s.ChildRounding = 7; s.FrameRounding = 7; s.GrabRounding = 7; s.PopupRounding = 7; s.ScrollbarRounding = 9;
    s.WindowBorderSize = 1; s.FrameBorderSize = 0;
    s.WindowPadding = ImVec2(12, 12); s.FramePadding = ImVec2(10, 6); s.ItemSpacing = ImVec2(9, 8);
    s.ScrollbarSize = 13; s.GrabMinSize = 14;
    ImVec4* c = s.Colors;
    c[ImGuiCol_WindowBg]        = ImVec4(0.06f, 0.07f, 0.09f, 0.95f);
    c[ImGuiCol_Border]          = ImVec4(0.20f, 0.42f, 0.75f, 0.55f);
    c[ImGuiCol_TitleBg]         = ImVec4(0.08f, 0.10f, 0.14f, 1.0f);
    c[ImGuiCol_TitleBgActive]   = ImVec4(0.11f, 0.33f, 0.66f, 1.0f);
    c[ImGuiCol_FrameBg]         = ImVec4(0.14f, 0.16f, 0.21f, 1.0f);
    c[ImGuiCol_FrameBgHovered]  = ImVec4(0.18f, 0.34f, 0.58f, 1.0f);
    c[ImGuiCol_CheckMark]       = ImVec4(0.30f, 0.70f, 1.00f, 1.0f);
    c[ImGuiCol_SliderGrab]      = ImVec4(0.26f, 0.59f, 0.98f, 1.0f);
    c[ImGuiCol_Button]          = ImVec4(0.16f, 0.30f, 0.52f, 1.0f);
    c[ImGuiCol_ButtonHovered]   = ImVec4(0.22f, 0.42f, 0.70f, 1.0f);
    c[ImGuiCol_Header]          = ImVec4(0.16f, 0.30f, 0.52f, 0.8f);
}

// ───────────────────────────── menu ─────────────────────────────
static void DrawMenu() {
    if (!g_menuOpen) return;
    ImGui::SetNextWindowSize(ImVec2(300, 0), ImGuiCond_FirstUseEver);
    ImGui::SetNextWindowPos(ImVec2(60, 40), ImGuiCond_FirstUseEver);
    // draggable + collapsible (collapse arrow on the title bar)
    if (ImGui::Begin("MLBB ESP  \xC2\xAB radar \xC2\xBB", &g_menuOpen)) {
        ImGui::Checkbox("Enabled", &g_cfg.enabled);
        ImGui::Separator();
        ImGui::Columns(2, nullptr, false);
        ImGui::Checkbox("Boxes", &g_cfg.boxes);
        ImGui::Checkbox("HP text", &g_cfg.showHp);
        ImGui::Checkbox("Snaplines", &g_cfg.snaplines);
        ImGui::NextColumn();
        ImGui::Checkbox("Radar", &g_cfg.radar);
        ImGui::Checkbox("Show allies", &g_cfg.showAllies);
        ImGui::Checkbox("Debug", &g_cfg.debug);
        ImGui::Columns(1);
        ImGui::Separator();
        ImGui::SliderFloat("Box height", &g_cfg.height, 0.5f, 4.0f, "%.2f");
        ImGui::SliderFloat("Box width",  &g_cfg.widthFac, 0.15f, 1.0f, "%.2f");
        ImGui::SliderFloat("Radar range",&g_cfg.radarRange, 20.0f, 120.0f, "%.0f");
        ImGui::Separator();
        ImGui::ColorEdit3("Enemy", g_cfg.enemyCol, ImGuiColorEditFlags_NoInputs);
        ImGui::SameLine(); ImGui::ColorEdit3("Ally", g_cfg.allyCol, ImGuiColorEditFlags_NoInputs);
        ImGui::SameLine(); ImGui::ColorEdit3("Line", g_cfg.lineCol, ImGuiColorEditFlags_NoInputs);
        ImGui::Separator();

        int enemies = 0, allies = 0;
        for (void* p : g_entities) { Rel r = rel_of((uintptr_t)p); if (r == REL_ENEMY) ++enemies; else if (r == REL_ALLY) ++allies; }
        ImGui::Text("heroes %zu  enemy %d  ally %d  cam %s",
                    g_entities.size(), enemies, allies, get_camera() ? "ok" : "--");

        ImGui::Separator();
        ImGui::PushStyleColor(ImGuiCol_Button,        ImVec4(0.66f, 0.16f, 0.16f, 1.0f));
        ImGui::PushStyleColor(ImGuiCol_ButtonHovered, ImVec4(0.82f, 0.24f, 0.24f, 1.0f));
        if (!g_confirmReset) {
            if (ImGui::Button("Reset device id + logout", ImVec2(-1, 0))) g_confirmReset = true;
        } else {
            ImGui::TextWrapped("New device id, wipes login, restarts game.");
            if (ImGui::Button("CONFIRM reset", ImVec2(-1, 0))) { g_confirmReset = false; reset_account(); }
            if (ImGui::Button("Cancel",        ImVec2(-1, 0)))   g_confirmReset = false;
        }
        ImGui::PopStyleColor(2);
        register_window_rect();
    }
    ImGui::End();
}

// ───────────────────────────── debug ─────────────────────────────
static void DrawDebug() {
    if (!g_cfg.debug) return;
    ImGui::SetNextWindowSize(ImVec2(520, 0), ImGuiCond_FirstUseEver);
    ImGui::SetNextWindowPos(ImVec2(60, 300), ImGuiCond_FirstUseEver);
    if (ImGui::Begin("ESP debug", &g_cfg.debug)) {
        ImGui::Text("base 0x%llx | il2cpp %s | BM %p | localCamp %d",
                    (unsigned long long)g_imageBase, g_il2cppReady ? "ok" : "NO", g_bmCached, g_localCamp);
        ImGui::Text("heroes %zu | cam %p | self %s", g_entities.size(), get_camera(), g_haveSelf ? "yes" : "no");
        ImGui::Separator();
        void* cam = get_camera();
        int shown = 0;
        for (void* ptr : g_entities) {
            if (shown >= 8) break;
            uintptr_t e = (uintptr_t)ptr;
            Vector3 p = ent_pos(e);
            float sx = 0, sy = 0, z = -1; bool ok = world_to_screen(cam, p, sx, sy, &z);
            const char* rl = rel_of(e) == REL_SELF ? "self" : rel_of(e) == REL_ALLY ? "ally" : "enemy";
            ImGui::Text("#%d %-5s camp=%d hp=%d pos(%.1f,%.1f,%.1f) %s scr(%.0f,%.0f)",
                        shown, rl, ent_camp(e), ent_hp(e), p.x, p.y, p.z, ok ? "OK" : "--", sx, sy);
            ++shown;
        }
        register_window_rect();
    }
    ImGui::End();
}

// ───────────────────────────── radar ─────────────────────────────
static void DrawRadar() {
    if (!g_cfg.radar) return;
    ImVec2 vp = ImGui::GetMainViewport()->Size;
    ImGui::SetNextWindowSize(ImVec2(190, 190), ImGuiCond_FirstUseEver);
    ImGui::SetNextWindowPos(ImVec2(vp.x - 205, 40), ImGuiCond_FirstUseEver);
    if (ImGui::Begin("Radar", &g_cfg.radar, ImGuiWindowFlags_NoScrollbar)) {
        ImVec2 p0 = ImGui::GetCursorScreenPos();
        ImVec2 avail = ImGui::GetContentRegionAvail();
        float sz = avail.x < avail.y ? avail.x : avail.y;
        ImVec2 c(p0.x + sz * 0.5f, p0.y + sz * 0.5f);
        float half = sz * 0.5f - 4.0f;
        ImDrawList* dl = ImGui::GetWindowDrawList();
        dl->AddRectFilled(p0, ImVec2(p0.x + sz, p0.y + sz), IM_COL32(10, 12, 16, 220), 6);
        dl->AddRect(p0, ImVec2(p0.x + sz, p0.y + sz), IM_COL32(60, 110, 180, 180), 6);
        dl->AddLine(ImVec2(c.x, p0.y), ImVec2(c.x, p0.y + sz), IM_COL32(50, 70, 100, 120));
        dl->AddLine(ImVec2(p0.x, c.y), ImVec2(p0.x + sz, c.y), IM_COL32(50, 70, 100, 120));

        Vector3 origin = g_haveSelf ? g_selfPos : Vector3{0, 0, 0};
        float scl = half / (g_cfg.radarRange > 1 ? g_cfg.radarRange : 1);
        const ImU32 enemyC = ImGui::ColorConvertFloat4ToU32(ImVec4(g_cfg.enemyCol[0], g_cfg.enemyCol[1], g_cfg.enemyCol[2], 1));
        const ImU32 allyC  = ImGui::ColorConvertFloat4ToU32(ImVec4(g_cfg.allyCol[0],  g_cfg.allyCol[1],  g_cfg.allyCol[2],  1));

        for (void* ptr : g_entities) {
            uintptr_t e = (uintptr_t)ptr;
            Rel r = rel_of(e);
            if (ent_dead(e) || ent_hp(e) <= 0) continue;
            Vector3 pos = ent_pos(e);
            float dx = (pos.x - origin.x) * scl;
            float dy = (pos.z - origin.z) * scl;        // world Z -> radar vertical
            if (dx < -half) dx = -half; if (dx > half) dx = half;
            if (dy < -half) dy = -half; if (dy > half) dy = half;
            ImVec2 pt(c.x + dx, c.y - dy);
            if (r == REL_SELF) dl->AddCircleFilled(pt, 4, IM_COL32(255, 255, 255, 255));
            else               dl->AddCircleFilled(pt, 3.5f, r == REL_ENEMY ? enemyC : allyC);
        }
        ImGui::Dummy(ImVec2(sz, sz));
        register_window_rect();
    }
    ImGui::End();
}

// ───────────────────────────── ESP ─────────────────────────────
static void DrawESP() {
    if (!g_cfg.enabled) return;
    void* cam = get_camera();
    if (!cam) return;

    ImDrawList* dl = ImGui::GetForegroundDrawList();
    ImGuiIO& io = ImGui::GetIO();
    ImVec2 origin(io.DisplaySize.x * 0.5f, io.DisplaySize.y);
    const float W = io.DisplaySize.x, H = io.DisplaySize.y;

    const ImU32 enemyC = ImGui::ColorConvertFloat4ToU32(ImVec4(g_cfg.enemyCol[0], g_cfg.enemyCol[1], g_cfg.enemyCol[2], 1));
    const ImU32 allyC  = ImGui::ColorConvertFloat4ToU32(ImVec4(g_cfg.allyCol[0],  g_cfg.allyCol[1],  g_cfg.allyCol[2],  1));
    const ImU32 lineC  = ImGui::ColorConvertFloat4ToU32(ImVec4(g_cfg.lineCol[0],  g_cfg.lineCol[1],  g_cfg.lineCol[2],  1));

    for (void* ptr : g_entities) {
        uintptr_t e = (uintptr_t)ptr;
        Rel r = rel_of(e);
        if (r == REL_SELF) continue;
        if (r == REL_ALLY && !g_cfg.showAllies) continue;
        if (ent_hp(e) <= 0 || ent_dead(e)) continue;

        Vector3 feet = ent_pos(e);
        Vector3 head = { feet.x, feet.y + g_cfg.height, feet.z };
        float fx, fy, hx, hy;
        if (!world_to_screen(cam, feet, fx, fy)) continue;
        if (!world_to_screen(cam, head, hx, hy)) continue;
        if (fx < -80 || fx > W + 80 || fy < -80 || fy > H + 80) continue;   // off-screen cull

        float h = fy - hy; if (h < 6) h = 6;
        float w = h * g_cfg.widthFac;
        ImU32 col = (r == REL_ENEMY) ? enemyC : allyC;

        if (g_cfg.snaplines) dl->AddLine(origin, ImVec2(fx, fy), lineC, 1.2f);
        if (g_cfg.boxes) {
            dl->AddRect(ImVec2(hx - w * 0.5f, hy), ImVec2(fx + w * 0.5f, fy), col, 2.0f, 0, 1.6f);
            dl->AddRect(ImVec2(hx - w * 0.5f - 1, hy - 1), ImVec2(fx + w * 0.5f + 1, fy + 1), IM_COL32(0, 0, 0, 160), 2.0f, 0, 1.0f);
        }
        if (g_cfg.showHp) {
            int hp = ent_hp(e);
            float bw = w; ImVec2 bp(hx - w * 0.5f, hy - 6);
            float frac = hp > 0 ? (hp > 10000 ? 1.0f : hp / 10000.0f) : 0; // rough bar; hp scale varies
            dl->AddRectFilled(bp, ImVec2(bp.x + bw, bp.y + 3), IM_COL32(0, 0, 0, 180));
            dl->AddRectFilled(bp, ImVec2(bp.x + bw * frac, bp.y + 3), col);
            char buf[32]; snprintf(buf, sizeof(buf), "%d", hp);
            dl->AddText(ImVec2(hx - w * 0.5f, hy - 20), col, buf);
        }
    }
}

static void DrawOverlayUI() {
    g_hitRects.clear();
    refresh_entities();
    // floating toggle button
    ImGui::SetNextWindowPos(ImVec2(18, 18), ImGuiCond_FirstUseEver);
    ImGui::SetNextWindowSize(ImVec2(58, 58), ImGuiCond_Always);
    ImGui::Begin("##fab", nullptr,
                 ImGuiWindowFlags_NoTitleBar | ImGuiWindowFlags_NoResize |
                 ImGuiWindowFlags_NoScrollbar | ImGuiWindowFlags_NoSavedSettings);
    if (ImGui::Button("ESP", ImVec2(40, 40))) g_menuOpen = !g_menuOpen;
    register_window_rect();
    ImGui::End();

    DrawMenu();
    DrawRadar();
    DrawDebug();
    DrawESP();
}

// ───────────────────────────── overlay: MTKView (render + touch) ─────────────────────────────
@interface ESPMetalView : MTKView <MTKViewDelegate>
@property (nonatomic, strong) id<MTLCommandQueue> queue;
@end
@implementation ESPMetalView { double _last; }
- (instancetype)initWithFrame:(CGRect)frame device:(id<MTLDevice>)dev {
    self = [super initWithFrame:frame device:dev];
    if (self) {
        self.delegate = self;
        self.queue = [dev newCommandQueue];
        self.opaque = NO; self.backgroundColor = [UIColor clearColor]; self.layer.opaque = NO;
        self.clearColor = MTLClearColorMake(0, 0, 0, 0);
        self.framebufferOnly = NO; self.preferredFramesPerSecond = 60;
        self.multipleTouchEnabled = YES; self.userInteractionEnabled = YES;

        ImGui::CreateContext();
        ImGuiIO& io = ImGui::GetIO();
        io.IniFilename = NULL;
        io.FontGlobalScale = 1.15f;         // compact, readable
        apply_style();
        ImGui_ImplMetal_Init(dev);
        _last = 0;
    }
    return self;
}
- (void)feedTouch:(UITouch*)t down:(int)state {
    CGPoint p = [t locationInView:self];
    ImGuiIO& io = ImGui::GetIO();
    io.AddMousePosEvent((float)p.x, (float)p.y);
    if (state >= 0) io.AddMouseButtonEvent(0, state == 1);
}
- (void)touchesBegan:(NSSet<UITouch*>*)ts withEvent:(UIEvent*)e     { [self feedTouch:ts.anyObject down:1]; }
- (void)touchesMoved:(NSSet<UITouch*>*)ts withEvent:(UIEvent*)e     { [self feedTouch:ts.anyObject down:-1]; }
- (void)touchesEnded:(NSSet<UITouch*>*)ts withEvent:(UIEvent*)e     { [self feedTouch:ts.anyObject down:0]; }
- (void)touchesCancelled:(NSSet<UITouch*>*)ts withEvent:(UIEvent*)e { [self feedTouch:ts.anyObject down:0]; }
- (void)mtkView:(MTKView*)view drawableSizeWillChange:(CGSize)size {}
- (void)drawInMTKView:(MTKView*)view {
    id<CAMetalDrawable> drawable = view.currentDrawable;
    MTLRenderPassDescriptor* rpd = view.currentRenderPassDescriptor;
    if (!drawable || !rpd) return;
    ImGuiIO& io = ImGui::GetIO();
    io.DisplaySize = ImVec2((float)view.bounds.size.width, (float)view.bounds.size.height);
    io.DisplayFramebufferScale = ImVec2((float)view.contentScaleFactor, (float)view.contentScaleFactor);
    double now = CACurrentMediaTime();
    io.DeltaTime = _last > 0 ? (float)(now - _last) : (1.0f / 60.0f);
    _last = now;
    id<MTLCommandBuffer> cb = [self.queue commandBuffer];
    ImGui_ImplMetal_NewFrame(rpd);
    ImGui::NewFrame();
    DrawOverlayUI();
    ImGui::Render();
    id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rpd];
    ImGui_ImplMetal_RenderDrawData(ImGui::GetDrawData(), cb, enc);
    [enc endEncoding];
    [cb presentDrawable:drawable];
    [cb commit];
}
@end

// landscape-locked host so the overlay never flips sideways relative to the game
@interface ESPViewController : UIViewController @end
@implementation ESPViewController
- (BOOL)shouldAutorotate { return NO; }
- (BOOL)prefersStatusBarHidden { return YES; }
- (UIInterfaceOrientationMask)supportedInterfaceOrientations { return UIInterfaceOrientationMaskLandscape; }
- (UIInterfaceOrientation)preferredInterfaceOrientationForPresentation { return UIInterfaceOrientationLandscapeRight; }
@end

@interface ESPWindow : UIWindow @end
@implementation ESPWindow
- (UIView*)hitTest:(CGPoint)point withEvent:(UIEvent*)event {
    if (point_in_ui((float)point.x, (float)point.y)) return [super hitTest:point withEvent:event];
    return nil;
}
@end

// ───────────────────────────── bootstrap ─────────────────────────────
static ESPWindow*    g_window;
static ESPMetalView* g_view;

static void build_overlay() {
    UIWindowScene* scene = nil;
    for (UIScene* s in UIApplication.sharedApplication.connectedScenes) {
        if ([s isKindOfClass:[UIWindowScene class]] &&
            s.activationState == UISceneActivationStateForegroundActive) { scene = (UIWindowScene*)s; break; }
    }
    if (!scene) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ build_overlay(); });
        return;
    }
    CGRect bounds = scene.coordinateSpace.bounds;
    id<MTLDevice> dev = MTLCreateSystemDefaultDevice();

    g_window = [[ESPWindow alloc] initWithWindowScene:scene];
    g_window.frame = bounds;
    g_window.windowLevel = UIWindowLevelAlert + 100;
    g_window.backgroundColor = [UIColor clearColor];
    g_window.opaque = NO; g_window.userInteractionEnabled = YES;

    ESPViewController* vc = [ESPViewController new];
    g_view = [[ESPMetalView alloc] initWithFrame:bounds device:dev];
    g_view.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    vc.view = g_view;
    g_window.rootViewController = vc;
    g_window.hidden = NO;
}

%ctor {
    spoof_load();
    g_imageBase = image_base(off::IL2CPP_IMAGE);
    il2cpp_init();
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(4.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{ build_overlay(); });
}
