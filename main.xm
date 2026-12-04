// main.mm — MLBB IL2CPP ESP overlay (iOS / Theos / ImGui / Metal)
// Self-contained transparent Metal overlay window: does NOT hook the game's renderer.
// Offsets baked from mlbb_dump.json (module UnityFramework, base 0x10d690000). Entity = ShowEntity.
//
//  game hooks:  ShowEntity::Unity_OnUpdate -> collect entities;  Camera::WorldToScreenPoint -> cache cam.
//  overlay:     own UIWindow + MTKView + ImGui; touch bridge (UITouch -> ImGui) with pass-through;
//               floating button toggles the menu; menu drives all draw options at runtime.

#import <substrate.h>
#import <mach-o/dyld.h>
#import <mach/mach.h>
#import <UIKit/UIKit.h>
#import <Metal/Metal.h>
#import <MetalKit/MetalKit.h>
#import <QuartzCore/QuartzCore.h>
#import <AdSupport/AdSupport.h>
#import <Security/Security.h>
#import <vector>
#import <mutex>
#import <atomic>
#import <cstdint>
#import <cstdio>
#import <cstring>
#import "imgui.h"
#import "imgui_impl_metal.h"

// ───────────────────────────── offsets (REAL, from dump) ─────────────────────────────
namespace off {
    static const char* IL2CPP_IMAGE = "UnityFramework";

    static const uintptr_t SHOWENTITY_UPDATE_RVA = 0x16dcb78; // ShowEntity::Unity_OnUpdate(this)
    static const uintptr_t CAM_W2S1_RVA          = 0x22de44c; // Camera::WorldToScreenPoint(Vector3)      <- we call
    static const uintptr_t CAM_W2S2_RVA          = 0x22de2c0; // Camera::WorldToScreenPoint(Vector3,eye)  <- hook only
    static const uintptr_t CAM_CULLINGMASK_RVA   = 0x22ddaf8; // Camera::get_cullingMask()
    static const uintptr_t CAM_GET_MAIN_RVA      = 0x22de668; // Camera::get_main()  (fallback)

    static const uintptr_t F_POS      = 0x2a0;  // m_vUnityCachePosition (Vector3, Unity world)
    static const uintptr_t F_HP       = 0x1ac;  // m_Hp                  (int32)
    static const uintptr_t F_SELF     = 0x250;  // m_bSelf               (bool)
    static const uintptr_t F_SAMECAMP = 0x2b1;  // m_bSameCampType       (bool -> ally)
    static const uintptr_t F_DEADANIM = 0x291;  // m_bDeadAnima          (bool)

    static const int32_t UI_LAYER_BIT = (1 << 5); // Unity default "UI" layer; adjust if MLBB remaps
}

// ───────────────────────────── runtime settings ─────────────────────────────
struct Settings {
    bool  enabled   = true;
    bool  boxes     = true;
    bool  showHp    = true;
    bool  snaplines = false;
    float height    = 2.0f;
    float widthFac  = 0.45f;
    float boxCol[4] = {1.0f, 0.16f, 0.16f, 1.0f};
    float lineCol[4]= {1.0f, 0.85f, 0.20f, 1.0f};
    bool  debug     = false;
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
static uintptr_t image_base(const char* name) {
    for (uint32_t i = 0; i < _dyld_image_count(); ++i) {
        const char* n = _dyld_get_image_name(i);
        if (n && strstr(n, name)) return (uintptr_t)_dyld_get_image_header(i);
    }
    return 0;
}
template <typename Fn>
static Fn resolve(uintptr_t rva) {
    static uintptr_t base = image_base(off::IL2CPP_IMAGE);
    return (base && rva) ? (Fn)(base + rva) : (Fn)nullptr;
}

// ───────────────────────────── entity accessors ─────────────────────────────
static inline Vector3 ent_pos(uintptr_t e)  { return read<Vector3>(e + off::F_POS); }
static inline int32_t ent_hp(uintptr_t e)   { return read<int32_t>(e + off::F_HP); }
static inline bool    ent_self(uintptr_t e) { return read<uint8_t>(e + off::F_SELF) != 0; }
static inline bool    ent_ally(uintptr_t e) { return read<uint8_t>(e + off::F_SAMECAMP) != 0; }
static inline bool    ent_dead(uintptr_t e) { return read<uint8_t>(e + off::F_DEADANIM) != 0; }

// ───────────────────────────── globals ─────────────────────────────
static std::vector<void*> activeEntities;
static std::mutex         entMtx;
static std::atomic<void*> g_camera{nullptr};

// debug instrumentation
static uintptr_t              g_imageBase = 0;
static std::atomic<uint64_t>  g_entHookCalls{0};
static std::atomic<uint64_t>  g_w2s1Calls{0};
static std::atomic<uint64_t>  g_w2s2Calls{0};

// interactive rects (points) ImGui owns this frame; the overlay window hit-tests against them
static std::vector<ImVec4> g_hitRects;
static std::mutex          g_rectMtx;

// ───────────────────────────── device identity spoof + session wipe ─────────────────────────────
// A HW ban keys off the device fingerprint, not the account. On reset we regenerate the spoofed
// identifiers (persisted, so one reset = one stable "new device") and drop the stored login so the
// next launch is a clean device with a fresh login prompt.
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
    spoof_regen();     // new persisted device identity
    wipe_keychain();   // drop the app's persisted device/login tokens
    wipe_cookies();    // drop session cookies

    // OPTIONAL hard wipe of login caches — confirm the path for your build before enabling,
    // this nukes the whole Caches dir:
    // NSString* caches = [NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES) firstObject];
    // [[NSFileManager defaultManager] removeItemAtPath:caches error:nil];

    // relaunch clean so the game re-reads the spoofed identity on next boot
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{ exit(0); });
}

// ───────────────────────────── game hook: ShowEntity::Unity_OnUpdate ─────────────────────────────
static void (*orig_EntUpdate)(void* self);
static void  hook_EntUpdate(void* self) {
    g_entHookCalls.fetch_add(1, std::memory_order_relaxed);
    if (self) {
        std::lock_guard<std::mutex> lk(entMtx);
        bool found = false;
        for (void* e : activeEntities) if (e == self) { found = true; break; }
        if (!found) activeEntities.push_back(self);
    }
    orig_EntUpdate(self);
}

// ───────────────────────────── camera gate + W2S hooks ─────────────────────────────
typedef int32_t (*GetMask_t)(void* cam);
typedef Vector3 (*W2S1_t)(void* cam, Vector3 w);
typedef Vector3 (*W2S2_t)(void* cam, Vector3 w, int eye);
typedef void*   (*GetMain_t)();

static Vector3 (*orig_W2S1)(void* cam, Vector3 w);
static Vector3 (*orig_W2S2)(void* cam, Vector3 w, int eye);

static bool is_world_cam(void* cam) {
    static GetMask_t gm = resolve<GetMask_t>(off::CAM_CULLINGMASK_RVA);
    if (!gm || !cam) return cam != nullptr;
    int32_t mask = gm(cam);
    return mask != 0 && (mask & ~off::UI_LAYER_BIT) != 0;
}
static Vector3 hook_W2S1(void* self, Vector3 w) {
    g_w2s1Calls.fetch_add(1, std::memory_order_relaxed);
    if (self && is_world_cam(self)) g_camera.store(self, std::memory_order_relaxed);
    return orig_W2S1(self, w);
}
static Vector3 hook_W2S2(void* self, Vector3 w, int eye) {
    g_w2s2Calls.fetch_add(1, std::memory_order_relaxed);
    if (self && is_world_cam(self)) g_camera.store(self, std::memory_order_relaxed);
    return orig_W2S2(self, w, eye);
}
static void* get_camera() {
    if (void* c = g_camera.load(std::memory_order_relaxed)) return c;
    static GetMain_t getmain = resolve<GetMain_t>(off::CAM_GET_MAIN_RVA);
    return getmain ? getmain() : nullptr;
}
static bool world_to_screen(void* cam, Vector3 world, float& sx, float& sy) {
    if (!cam || !orig_W2S1) return false;
    Vector3 s = orig_W2S1(cam, world);
    if (s.z <= 0.0f) return false;
    sx = s.x;
    sy = ImGui::GetIO().DisplaySize.y - s.y;   // Unity bottom-left -> ImGui top-left
    return true;
}

// ───────────────────────────── prune dead/null ─────────────────────────────
static void cleanup_entities() {
    std::lock_guard<std::mutex> lk(entMtx);
    for (size_t i = 0; i < activeEntities.size();) {
        uintptr_t e = (uintptr_t)activeEntities[i];
        if (!valid_ptr(e) || ent_hp(e) <= 0 || ent_dead(e)) {
            activeEntities[i] = activeEntities.back();
            activeEntities.pop_back();
        } else ++i;
    }
}

// ───────────────────────────── UI helpers ─────────────────────────────
static void register_rect(ImVec2 pos, ImVec2 size) {
    g_hitRects.push_back(ImVec4(pos.x, pos.y, size.x, size.y));
}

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
    ImGui::Checkbox("Debug overlay", &g_cfg.debug);
    ImGui::Separator();
    ImGui::SliderFloat("Height",    &g_cfg.height,   0.5f, 5.0f, "%.2f");
    ImGui::SliderFloat("Box width", &g_cfg.widthFac, 0.15f, 1.0f, "%.2f");
    ImGui::Separator();
    ImGui::ColorEdit3("Box color",  g_cfg.boxCol);
    ImGui::ColorEdit3("Line color", g_cfg.lineCol);
    ImGui::Separator();

    int n;
    { std::lock_guard<std::mutex> lk(entMtx); n = (int)activeEntities.size(); }
    ImGui::Text("Entities: %d   Cam: %s", n,
                g_camera.load(std::memory_order_relaxed) ? "locked" : "searching...");

    ImGui::Separator();
    ImGui::PushStyleColor(ImGuiCol_Button,        (ImVec4)ImColor(170, 40, 40));
    ImGui::PushStyleColor(ImGuiCol_ButtonHovered, (ImVec4)ImColor(210, 60, 60));
    if (!g_confirmReset) {
        if (ImGui::Button("Reset device id + logout", ImVec2(-1, 0)))
            g_confirmReset = true;
    } else {
        ImGui::TextWrapped("New device id, wipes login, restarts game.");
        if (ImGui::Button("CONFIRM reset", ImVec2(-1, 0))) { g_confirmReset = false; reset_account(); }
        if (ImGui::Button("Cancel",        ImVec2(-1, 0)))   g_confirmReset = false;
    }
    ImGui::PopStyleColor(2);
    if (g_spoofIDFV.length)
        ImGui::TextDisabled("devid %.8s", g_spoofIDFV.UTF8String);

    register_rect(ImGui::GetWindowPos(), ImGui::GetWindowSize());
    ImGui::End();
}

static void DrawESP() {
    if (!g_cfg.enabled) return;
    cleanup_entities();

    void* cam = get_camera();
    if (!cam) return;

    ImDrawList* dl = ImGui::GetForegroundDrawList();
    ImGuiIO& io = ImGui::GetIO();
    ImVec2 origin(io.DisplaySize.x * 0.5f, io.DisplaySize.y);   // snapline anchor

    const ImU32 boxC  = ImGui::ColorConvertFloat4ToU32(ImVec4(g_cfg.boxCol[0],  g_cfg.boxCol[1],  g_cfg.boxCol[2],  1.0f));
    const ImU32 lineC = ImGui::ColorConvertFloat4ToU32(ImVec4(g_cfg.lineCol[0], g_cfg.lineCol[1], g_cfg.lineCol[2], 1.0f));

    std::lock_guard<std::mutex> lk(entMtx);
    for (void* ptr : activeEntities) {
        uintptr_t e = (uintptr_t)ptr;
        if (!valid_ptr(e)) continue;
        if (ent_self(e) || ent_ally(e)) continue;

        Vector3 feet = ent_pos(e);
        Vector3 head = { feet.x, feet.y + g_cfg.height, feet.z };

        float fx, fy, hx, hy;
        if (!world_to_screen(cam, feet, fx, fy)) continue;
        if (!world_to_screen(cam, head, hx, hy)) continue;

        float h = fy - hy;
        float w = h * g_cfg.widthFac;
        if (h < 2.0f) continue;

        if (g_cfg.snaplines)
            dl->AddLine(origin, ImVec2(fx, fy), lineC, 1.2f);
        if (g_cfg.boxes)
            dl->AddRect(ImVec2(hx - w * 0.5f, hy), ImVec2(hx + w * 0.5f, fy), boxC, 0.0f, 0, 1.5f);
        if (g_cfg.showHp) {
            char buf[48];
            snprintf(buf, sizeof(buf), "HP %d", ent_hp(e));
            dl->AddText(ImVec2(hx - w * 0.5f, hy - 16), boxC, buf);
        }
    }
}

// Debug panel: shows where the ESP pipeline breaks — hook install, call counts, camera, raw+projected coords.
static void DrawDebug() {
    if (!g_cfg.debug) return;
    ImGui::SetNextWindowSize(ImVec2(520, 0), ImGuiCond_FirstUseEver);
    ImGui::SetNextWindowPos(ImVec2(90, 360), ImGuiCond_FirstUseEver);
    ImGui::Begin("ESP debug", &g_cfg.debug);

    ImGui::Text("image base: 0x%llx", (unsigned long long)g_imageBase);
    ImGui::Text("hooks installed: ent=%s  w2s1=%s  w2s2=%s",
                orig_EntUpdate ? "OK" : "FAIL",
                orig_W2S1 ? "OK" : "FAIL",
                orig_W2S2 ? "OK" : "FAIL");
    ImGui::Text("hook calls: entUpd=%llu  w2s1=%llu  w2s2=%llu",
                (unsigned long long)g_entHookCalls.load(),
                (unsigned long long)g_w2s1Calls.load(),
                (unsigned long long)g_w2s2Calls.load());

    void* cam = g_camera.load(std::memory_order_relaxed);
    void* gm  = nullptr;
    { static GetMain_t f = resolve<GetMain_t>(off::CAM_GET_MAIN_RVA); if (f) gm = f(); }
    ImGui::Text("camera: cached=%p  get_main=%p", cam, gm);

    size_t n = 0;
    std::vector<void*> snap;
    { std::lock_guard<std::mutex> lk(entMtx);
      n = activeEntities.size();
      for (size_t i = 0; i < n && i < 6; ++i) snap.push_back(activeEntities[i]); }
    ImGui::Text("entities tracked: %zu  (showing %zu)", n, snap.size());
    ImGui::Separator();

    void* pcam = cam ? cam : gm;
    int idx = 0;
    for (void* ptr : snap) {
        uintptr_t e = (uintptr_t)ptr;
        if (!valid_ptr(e)) { ImGui::Text("#%d %p  INVALID PTR", idx, ptr); ++idx; continue; }

        Vector3 p = ent_pos(e);
        int   hp  = ent_hp(e);
        bool  slf = ent_self(e), al = ent_ally(e), dd = ent_dead(e);

        float sx = 0, sy = 0, z = -1; bool ok = false;
        if (pcam && orig_W2S1) {
            Vector3 s = orig_W2S1(pcam, p);
            z = s.z;
            if (z > 0) { ok = true; sx = s.x; sy = ImGui::GetIO().DisplaySize.y - s.y; }
        }
        ImGui::Text("#%d self=%d ally=%d dead=%d hp=%d", idx, slf, al, dd, hp);
        ImGui::Text("   pos %.1f %.1f %.1f | w2s %s z=%.1f scr(%.0f,%.0f)",
                    p.x, p.y, p.z, ok ? "OK" : "--", z, sx, sy);
        ++idx;
    }

    register_rect(ImGui::GetWindowPos(), ImGui::GetWindowSize());
    ImGui::End();
}

// floating button + menu + esp, and rebuild the hit-rect list for this frame.
// Render loop and UIKit touches both run on the main thread, so register/read need no extra sync.
static void DrawOverlayUI() {
    { std::lock_guard<std::mutex> lk(g_rectMtx); g_hitRects.clear(); }

    // floating toggle button
    ImGui::SetNextWindowPos(ImVec2(18, 64), ImGuiCond_FirstUseEver);
    ImGui::SetNextWindowSize(ImVec2(64, 64), ImGuiCond_Always);
    ImGui::Begin("##fab", nullptr,
                 ImGuiWindowFlags_NoTitleBar | ImGuiWindowFlags_NoResize |
                 ImGuiWindowFlags_NoScrollbar | ImGuiWindowFlags_NoSavedSettings);
    if (ImGui::Button("ESP", ImVec2(44, 44))) g_menuOpen = !g_menuOpen;
    register_rect(ImGui::GetWindowPos(), ImGui::GetWindowSize());
    ImGui::End();

    DrawMenu();   // registers its rect when open
    DrawDebug();  // registers its rect when open
    DrawESP();    // foreground draw list, no interaction
}

static bool point_in_ui(float x, float y) {
    std::lock_guard<std::mutex> lk(g_rectMtx);
    for (const ImVec4& r : g_hitRects)
        if (x >= r.x && x <= r.x + r.z && y >= r.y && y <= r.y + r.w) return true;
    return false;
}

// ───────────────────────────── overlay: MTKView (render + touch bridge) ─────────────────────────────
@interface ESPMetalView : MTKView <MTKViewDelegate>
@property (nonatomic, strong) id<MTLCommandQueue> queue;
@end

@implementation ESPMetalView {
    double _last;
}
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
        io.ConfigFlags |= ImGuiConfigFlags_NavEnableKeyboard;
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
    if (point_in_ui((float)point.x, (float)point.y))
        return [super hitTest:point withEvent:event];   // over our UI -> we handle it
    return nil;                                          // elsewhere -> fall through to the game
}
@end

// ───────────────────────────── bootstrap ─────────────────────────────
static ESPWindow*     g_window;
static ESPMetalView*  g_view;

static void build_overlay() {
    UIWindowScene* scene = nil;
    for (UIScene* s in UIApplication.sharedApplication.connectedScenes) {
        if ([s isKindOfClass:[UIWindowScene class]] &&
            s.activationState == UISceneActivationStateForegroundActive) {
            scene = (UIWindowScene*)s; break;
        }
    }
    if (!scene) {   // scene not ready yet; retry shortly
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
    g_window.hidden = NO;   // show without becoming key (game keeps first responder)
}

// ───────────────────────────── install ─────────────────────────────
%ctor {
    spoof_load();   // load/generate the persisted device identity before any read is hooked

    uintptr_t base = image_base(off::IL2CPP_IMAGE);
    g_imageBase = base;
    if (base) {
        MSHookFunction((void*)(base + off::SHOWENTITY_UPDATE_RVA),
                       (void*)hook_EntUpdate, (void**)&orig_EntUpdate);
        MSHookFunction((void*)(base + off::CAM_W2S1_RVA),
                       (void*)hook_W2S1, (void**)&orig_W2S1);
        MSHookFunction((void*)(base + off::CAM_W2S2_RVA),
                       (void*)hook_W2S2, (void**)&orig_W2S2);
    }
    // build the overlay once the UI is up
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(4.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{ build_overlay(); });
}
