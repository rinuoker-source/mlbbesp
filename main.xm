// main.xm — MLBB IL2CPP ESP overlay (iOS / Theos / ImGui / Metal)  — POLL-BASED (no code hooks)
// Non-jailbroken sideload (Lcsign) blocks inline code patching, so MSHookFunction fails while ObjC
// IMP-swizzling (%hook) works. We therefore do NOT hook game functions: every frame we CALL the
// il2cpp runtime (resolved via dlsym) to pull BattleManager.Instance -> ShowEntity lists, and call
// Camera.get_main / WorldToScreenPoint directly. Offsets from mlbb_dump.json (module UnityFramework).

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
#import <atomic>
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
    static const uintptr_t SE_GETHP_RVA     = 0x16b7818; // ShowEntity::GetHP(this) -> int (live hp)

    // BattleManager (singleton via static field "Instance")
    static const uintptr_t BM_SHOWPLAYERS  = 0x78; // List<ShowEntity> m_ShowPlayers
    static const uintptr_t BM_SHOWMONSTERS = 0x80; // List<ShowEntity> m_ShowMonsters

    // List<T> + il2cpp array layout (64-bit)
    static const uintptr_t LIST_ITEMS  = 0x10; // List._items (T[])
    static const uintptr_t LIST_SIZE   = 0x18; // List._size (int)
    static const uintptr_t ARR_DATA    = 0x20; // first element of Il2CppArray

    // ShowEntity fields
    static const uintptr_t F_POS      = 0x2a0; // m_vUnityCachePosition (Vector3)
    static const uintptr_t F_HP       = 0x1ac; // m_Hp (int32)
    static const uintptr_t F_SELF     = 0x250; // m_bSelf (bool)
    static const uintptr_t F_SAMECAMP = 0x2b1; // m_bSameCampType (bool)
    static const uintptr_t F_DEADANIM = 0x291; // m_bDeadAnima (bool)
}

// ───────────────────────────── runtime settings ─────────────────────────────
struct Settings {
    bool  enabled   = true;
    bool  boxes     = true;
    bool  showHp    = true;
    bool  snaplines = false;
    bool  monsters  = false;   // also draw jungle monsters
    bool  debug     = false;
    float height    = 2.0f;
    float widthFac  = 0.45f;
    float boxCol[4] = {1.0f, 0.16f, 0.16f, 1.0f};
    float lineCol[4]= {1.0f, 0.85f, 0.20f, 1.0f};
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

// ───────────────────────────── il2cpp runtime API (dlsym — calls, not hooks) ─────────────────────────────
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

// BattleManager.Instance (static field) -> live singleton pointer (null before/after a match)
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
    if (s.z <= 0.0f) return false;
    ImGuiIO& io = ImGui::GetIO();
    float scale = io.DisplayFramebufferScale.x > 0 ? io.DisplayFramebufferScale.x : 1.0f;
    sx = s.x / scale;                       // Unity returns pixels; ImGui draws in points
    sy = io.DisplaySize.y - s.y / scale;    // + flip bottom-left -> top-left
    return true;
}

// ───────────────────────────── entity accessors ─────────────────────────────
typedef int32_t (*GetHp_t)(void*);
static inline Vector3 ent_pos(uintptr_t e)  { return read<Vector3>(e + off::F_POS); }
static inline int32_t ent_hp(uintptr_t e)   {               // live hp via method; raw field is 0
    static GetHp_t f = resolve<GetHp_t>(off::SE_GETHP_RVA);
    return f ? f((void*)e) : read<int32_t>(e + off::F_HP);
}
static inline bool    ent_self(uintptr_t e) { return read<uint8_t>(e + off::F_SELF) != 0; }
static inline bool    ent_ally(uintptr_t e) { return read<uint8_t>(e + off::F_SAMECAMP) != 0; }
static inline bool    ent_dead(uintptr_t e) { return read<uint8_t>(e + off::F_DEADANIM) != 0; }

// ───────────────────────────── per-frame entity rebuild (poll) ─────────────────────────────
static std::vector<void*> g_entities;       // rebuilt each frame on the main thread
static void* g_bmCached = nullptr;          // for debug

static void add_list(uintptr_t listPtr) {
    if (!valid_ptr(listPtr)) return;
    uintptr_t items = read<uintptr_t>(listPtr + off::LIST_ITEMS);
    int32_t   size  = read<int32_t>(listPtr + off::LIST_SIZE);
    if (!valid_ptr(items) || size <= 0 || size > 1024) return;
    for (int i = 0; i < size; ++i) {
        uintptr_t e = read<uintptr_t>(items + off::ARR_DATA + (uintptr_t)i * 8);
        if (valid_ptr(e)) g_entities.push_back((void*)e);
    }
}
static void refresh_entities() {
    g_entities.clear();
    uintptr_t bm = (uintptr_t)battle_manager();
    g_bmCached = (void*)bm;
    if (!bm) return;
    add_list(read<uintptr_t>(bm + off::BM_SHOWPLAYERS));
    if (g_cfg.monsters) add_list(read<uintptr_t>(bm + off::BM_SHOWMONSTERS));
}

// ───────────────────────────── device identity spoof + session wipe ─────────────────────────────
static NSString* g_spoofIDFV = nil;
static NSString* g_spoofIDFA = nil;
static bool      g_confirmReset = false;

static NSString* spoof_path() {
    NSString* lib = [NSSearchPathForDirectoriesInDomains(NSLibraryDirectory, NSUserDomainMask, YES) firstObject];
    return [lib stringByAppendingPathComponent:@"mlbbesp_devid.plist"];
}
static void spoof_save() {
    [@{ @"idfv": g_spoofIDFV ?: @"", @"idfa": g_spoofIDFA ?: @"" } writeToFile:spoof_path() atomically:YES];
}
static void spoof_regen() {
    g_spoofIDFV = [[NSUUID UUID] UUIDString];
    g_spoofIDFA = [[NSUUID UUID] UUIDString];
    spoof_save();
}
static void spoof_load() {
    NSDictionary* d = [NSDictionary dictionaryWithContentsOfFile:spoof_path()];
    g_spoofIDFV = [d[@"idfv"] length] ? d[@"idfv"] : nil;
    g_spoofIDFA = [d[@"idfa"] length] ? d[@"idfa"] : nil;
    if (!g_spoofIDFV || !g_spoofIDFA) spoof_regen();
}

%hook UIDevice
- (NSUUID*)identifierForVendor {
    if (g_spoofIDFV.length) return [[NSUUID alloc] initWithUUIDString:g_spoofIDFV];
    return %orig;
}
%end

%hook ASIdentifierManager
- (NSUUID*)advertisingIdentifier {
    if (g_spoofIDFA.length) return [[NSUUID alloc] initWithUUIDString:g_spoofIDFA];
    return %orig;
}
%end

static void wipe_keychain() {
    NSArray* classes = @[ (__bridge id)kSecClassGenericPassword,
                          (__bridge id)kSecClassInternetPassword,
                          (__bridge id)kSecClassCertificate,
                          (__bridge id)kSecClassKey,
                          (__bridge id)kSecClassIdentity ];
    for (id c in classes)
        SecItemDelete((__bridge CFDictionaryRef)@{ (__bridge id)kSecClass: c });
}
static void wipe_cookies() {
    NSHTTPCookieStorage* s = [NSHTTPCookieStorage sharedHTTPCookieStorage];
    for (NSHTTPCookie* ck in [s.cookies copy]) [s deleteCookie:ck];
}
static void reset_account() {
    spoof_regen();
    wipe_keychain();
    wipe_cookies();
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{ exit(0); });
}

// ───────────────────────────── interactive hit rects ─────────────────────────────
static std::vector<ImVec4> g_hitRects;
static void register_rect(ImVec2 pos, ImVec2 size) { g_hitRects.push_back(ImVec4(pos.x, pos.y, size.x, size.y)); }
static bool point_in_ui(float x, float y) {
    for (const ImVec4& r : g_hitRects)
        if (x >= r.x && x <= r.x + r.z && y >= r.y && y <= r.y + r.w) return true;
    return false;
}

// ───────────────────────────── menu ─────────────────────────────
static void DrawMenu() {
    if (!g_menuOpen) return;
    ImGui::SetNextWindowSize(ImVec2(330, 0), ImGuiCond_FirstUseEver);
    ImGui::SetNextWindowPos(ImVec2(90, 70), ImGuiCond_FirstUseEver);
    ImGui::Begin("MLBB ESP", &g_menuOpen, ImGuiWindowFlags_NoCollapse);

    ImGui::Checkbox("Enabled", &g_cfg.enabled);
    ImGui::Separator();
    ImGui::Checkbox("Boxes",     &g_cfg.boxes);
    ImGui::Checkbox("HP text",   &g_cfg.showHp);
    ImGui::Checkbox("Snaplines", &g_cfg.snaplines);
    ImGui::Checkbox("Monsters",  &g_cfg.monsters);
    ImGui::Checkbox("Debug overlay", &g_cfg.debug);
    ImGui::Separator();
    ImGui::SliderFloat("Height",    &g_cfg.height,   0.5f, 5.0f, "%.2f");
    ImGui::SliderFloat("Box width", &g_cfg.widthFac, 0.15f, 1.0f, "%.2f");
    ImGui::Separator();
    ImGui::ColorEdit3("Box color",  g_cfg.boxCol);
    ImGui::ColorEdit3("Line color", g_cfg.lineCol);
    ImGui::Separator();

    ImGui::Text("il2cpp: %s  BM: %p  ents: %zu",
                g_il2cppReady ? "ok" : "NO", g_bmCached, g_entities.size());

    ImGui::Separator();
    ImGui::PushStyleColor(ImGuiCol_Button,        (ImVec4)ImColor(170, 40, 40));
    ImGui::PushStyleColor(ImGuiCol_ButtonHovered, (ImVec4)ImColor(210, 60, 60));
    if (!g_confirmReset) {
        if (ImGui::Button("Reset device id + logout", ImVec2(-1, 0))) g_confirmReset = true;
    } else {
        ImGui::TextWrapped("New device id, wipes login, restarts game.");
        if (ImGui::Button("CONFIRM reset", ImVec2(-1, 0))) { g_confirmReset = false; reset_account(); }
        if (ImGui::Button("Cancel",        ImVec2(-1, 0)))   g_confirmReset = false;
    }
    ImGui::PopStyleColor(2);
    if (g_spoofIDFV.length) ImGui::TextDisabled("devid %.8s", g_spoofIDFV.UTF8String);

    register_rect(ImGui::GetWindowPos(), ImGui::GetWindowSize());
    ImGui::End();
}

// ───────────────────────────── debug ─────────────────────────────
static void DrawDebug() {
    if (!g_cfg.debug) return;
    ImGui::SetNextWindowSize(ImVec2(540, 0), ImGuiCond_FirstUseEver);
    ImGui::SetNextWindowPos(ImVec2(90, 360), ImGuiCond_FirstUseEver);
    ImGui::Begin("ESP debug", &g_cfg.debug);

    ImGui::Text("image base: 0x%llx", (unsigned long long)g_imageBase);
    ImGui::Text("il2cpp api: %s", g_il2cppReady ? "RESOLVED" : "MISSING (exports stripped)");
    ImGui::Text("  domain=%p assemblies=%p class_from_name=%p",
                (void*)p_domain_get, (void*)p_get_assemblies, (void*)p_class_from_name);
    ImGui::Text("  field_from_name=%p static_get=%p",
                (void*)p_class_get_field_from_name, (void*)p_field_static_get_value);
    ImGui::Text("camera get_main: %p", get_camera());
    ImGui::Text("BattleManager.Instance: %p", g_bmCached);
    ImGui::Text("entities tracked: %zu", g_entities.size());
    ImGui::Separator();

    void* cam = get_camera();
    int shown = 0;
    for (void* ptr : g_entities) {
        if (shown >= 6) break;
        uintptr_t e = (uintptr_t)ptr;
        if (!valid_ptr(e)) { ImGui::Text("#%d %p INVALID", shown, ptr); ++shown; continue; }
        Vector3 p = ent_pos(e);
        int hp = ent_hp(e); bool slf = ent_self(e), al = ent_ally(e), dd = ent_dead(e);
        float sx = 0, sy = 0, z = -1; bool ok = world_to_screen(cam, p, sx, sy, &z);
        ImGui::Text("#%d self=%d ally=%d dead=%d hp=%d", shown, slf, al, dd, hp);
        ImGui::Text("   pos %.1f %.1f %.1f | w2s %s z=%.1f scr(%.0f,%.0f)",
                    p.x, p.y, p.z, ok ? "OK" : "--", z, sx, sy);
        ++shown;
    }
    register_rect(ImGui::GetWindowPos(), ImGui::GetWindowSize());
    ImGui::End();
}

// ───────────────────────────── ESP draw ─────────────────────────────
static void DrawESP() {
    if (!g_cfg.enabled) return;
    void* cam = get_camera();
    if (!cam) return;

    ImDrawList* dl = ImGui::GetForegroundDrawList();
    ImGuiIO& io = ImGui::GetIO();
    ImVec2 originPt(io.DisplaySize.x * 0.5f, io.DisplaySize.y);

    const ImU32 boxC  = ImGui::ColorConvertFloat4ToU32(ImVec4(g_cfg.boxCol[0],  g_cfg.boxCol[1],  g_cfg.boxCol[2],  1.0f));
    const ImU32 lineC = ImGui::ColorConvertFloat4ToU32(ImVec4(g_cfg.lineCol[0], g_cfg.lineCol[1], g_cfg.lineCol[2], 1.0f));

    for (void* ptr : g_entities) {
        uintptr_t e = (uintptr_t)ptr;
        if (!valid_ptr(e)) continue;
        if (ent_self(e) || ent_ally(e)) continue;      // enemies only
        if (ent_hp(e) <= 0 || ent_dead(e)) continue;

        Vector3 feet = ent_pos(e);
        Vector3 head = { feet.x, feet.y + g_cfg.height, feet.z };

        float fx, fy, hx, hy;
        if (!world_to_screen(cam, feet, fx, fy)) continue;
        if (!world_to_screen(cam, head, hx, hy)) continue;

        float h = fy - hy;
        float w = h * g_cfg.widthFac;
        if (h < 2.0f) continue;

        if (g_cfg.snaplines) dl->AddLine(originPt, ImVec2(fx, fy), lineC, 1.2f);
        if (g_cfg.boxes)     dl->AddRect(ImVec2(hx - w * 0.5f, hy), ImVec2(hx + w * 0.5f, fy), boxC, 0.0f, 0, 1.5f);
        if (g_cfg.showHp) {
            char buf[48];
            snprintf(buf, sizeof(buf), "HP %d", ent_hp(e));
            dl->AddText(ImVec2(hx - w * 0.5f, hy - 16), boxC, buf);
        }
    }
}

static void DrawOverlayUI() {
    g_hitRects.clear();
    refresh_entities();   // poll game state once per frame

    ImGui::SetNextWindowPos(ImVec2(18, 64), ImGuiCond_FirstUseEver);
    ImGui::SetNextWindowSize(ImVec2(64, 64), ImGuiCond_Always);
    ImGui::Begin("##fab", nullptr,
                 ImGuiWindowFlags_NoTitleBar | ImGuiWindowFlags_NoResize |
                 ImGuiWindowFlags_NoScrollbar | ImGuiWindowFlags_NoSavedSettings);
    if (ImGui::Button("ESP", ImVec2(44, 44))) g_menuOpen = !g_menuOpen;
    register_rect(ImGui::GetWindowPos(), ImGui::GetWindowSize());
    ImGui::End();

    DrawMenu();
    DrawDebug();
    DrawESP();
}

// ───────────────────────────── overlay: MTKView (render + touch bridge) ─────────────────────────────
@interface ESPMetalView : MTKView <MTKViewDelegate>
@property (nonatomic, strong) id<MTLCommandQueue> queue;
@end

@implementation ESPMetalView { double _last; }
- (instancetype)initWithFrame:(CGRect)frame device:(id<MTLDevice>)dev {
    self = [super initWithFrame:frame device:dev];
    if (self) {
        self.delegate = self;
        self.queue = [dev newCommandQueue];
        self.opaque = NO;
        self.backgroundColor = [UIColor clearColor];
        self.layer.opaque = NO;
        self.clearColor = MTLClearColorMake(0, 0, 0, 0);
        self.framebufferOnly = NO;
        self.preferredFramesPerSecond = 60;
        self.multipleTouchEnabled = YES;
        self.userInteractionEnabled = YES;

        ImGui::CreateContext();
        ImGuiIO& io = ImGui::GetIO();
        io.IniFilename = NULL;
        ImGui::StyleColorsDark();
        ImGui::GetStyle().ScaleAllSizes(2.0f);
        io.FontGlobalScale = 2.0f;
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

// ───────────────────────────── overlay window (touch pass-through) ─────────────────────────────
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
    g_window.opaque = NO;
    g_window.userInteractionEnabled = YES;

    UIViewController* vc = [UIViewController new];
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
