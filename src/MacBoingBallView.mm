// MacBoingBallView.mm — macOS ScreenSaver view implementation

#import "MacBoingBallView.h"
#include "MacPlatform.h"
#include "core/BoingPhysics.h"
#include "core/BoingRenderer.h"
#include "core/BoingConfig.h"
#import <OpenGL/OpenGL.h>
#import <os/log.h>
#import <mach/mach.h>
#import <dispatch/dispatch.h>
static os_log_t getLog() {
    static os_log_t log = NULL;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        log = os_log_create("com.adamb3ll.BoingBallSaver", "screensaver");
    });
    return log;
}

@implementation MacBoingBallView

// Get the expected drawable pixel size (backing pixels) from the window's contentView.
// This represents what we WANT the OpenGL drawable size to be.
- (BOOL)getExpectedBackingPixelSizeW:(int*)outW h:(int*)outH {
    // Source A: contentView backing size (best when layout is correct)
    int w1 = 0, h1 = 0;
    if (self.window && self.window.contentView) {
        NSRect bounds = [self.window.contentView bounds];
        NSRect backingBounds = [self.window.contentView convertRectToBacking:bounds];
        w1 = (int)backingBounds.size.width;
        h1 = (int)backingBounds.size.height;
    } else {
        NSRect bounds = [self bounds];
        NSRect backingBounds = [self convertRectToBacking:bounds];
        w1 = (int)backingBounds.size.width;
        h1 = (int)backingBounds.size.height;
    }

    // Source B: screen frame in points × backingScaleFactor (often more stable after wake/KVM flips)
    int w2 = 0, h2 = 0;
    if (self.window && self.window.screen) {
        NSScreen* screen = self.window.screen;
        const CGFloat scale = [screen backingScaleFactor];
        const NSRect framePts = [screen frame];
        w2 = (int)lrint(framePts.size.width * scale);
        h2 = (int)lrint(framePts.size.height * scale);
    }

    // If the screensaver host temporarily creates a window that is NOT actually fullscreen on the target
    // NSScreen (we've seen "ultrawide screenId but retina-sized winFrame"), prefer the contentView backing
    // size so our viewport/physics match the actual drawable we can render into. We'll separately try to
    // nudge the window to the correct fullscreen frame during settling passes.
    BOOL windowMatchesScreen = YES;
    if (self.window && self.window.screen) {
        const NSRect wf = [self.window frame];
        const NSRect sf = [self.window.screen frame];
        const CGFloat eps = 1.0;
        windowMatchesScreen =
            (fabs(wf.size.width - sf.size.width) < eps) &&
            (fabs(wf.size.height - sf.size.height) < eps);
    }

    // Pick the candidate with the larger pixel area.
    // Important: width/height can trade off between monitors (e.g. ultrawide 5120×1440 vs retina 3360×1890),
    // so requiring both dimensions to be larger is wrong and can pin us to the smaller render size.
    int w = 0, h = 0;
    long long bestArea = 0;
    if (w1 > 0 && h1 > 0) {
        w = w1; h = h1;
        bestArea = (long long)w1 * (long long)h1;
    }
    if (windowMatchesScreen && w2 > 0 && h2 > 0) {
        const long long area2 = (long long)w2 * (long long)h2;
        if (area2 > bestArea) {
            w = w2; h = h2;
            bestArea = area2;
        }
    }

    if (w <= 0 || h <= 0) return NO;
    if (outW) *outW = w;
    if (outH) *outH = h;
    return YES;
}

// Get the ACTUAL OpenGL drawable backing size (in pixels) from the CGL context.
// If the context is bound to the wrong drawable (e.g. other monitor), this will reflect that.
- (BOOL)getCurrentDrawablePixelSizeW:(int*)outW h:(int*)outH {
    if (!_glContext) return NO;
    CGLContextObj cgl = [_glContext CGLContextObj];
    if (!cgl) return NO;
    GLint dims[2] = {0, 0};
    CGLError err = CGLGetParameter(cgl, kCGLCPSurfaceBackingSize, dims);
    if (err != kCGLNoError) return NO;
    if (dims[0] <= 0 || dims[1] <= 0) return NO;
    if (outW) *outW = (int)dims[0];
    if (outH) *outH = (int)dims[1];
    return YES;
}

// Rebind the OpenGL context to this view's drawable.
// In ScreenSaver hosts, the underlying drawable can occasionally be stale/wrong on the first run.
// Doing this at run start is cheap and tends to stabilise multi-monitor behaviour.
- (void)rebindOpenGLDrawableIfPossible {
    if (!_glContext) return;
    [_glContext makeCurrentContext];
    [_glContext clearDrawable];
    [_glContext setView:self];
    [_glContext update];
}

// Last-resort recovery: rebuild the OpenGL context + core modules once.
// This mimics the “second/third run fixes it” effect without requiring the user to re-run.
- (void)attemptGLRecoveryOnce {
    if (_didAttemptGLRecovery) return;
    _didAttemptGLRecovery = YES;
    if (!_glContext) return;

    // Clean up renderer GL resources while context is valid.
    if (_renderer) {
        [_glContext makeCurrentContext];
        _renderer->Cleanup();
        glFlush();
        [NSOpenGLContext clearCurrentContext];
    }

    // Recreate context + modules.
    [self cleanupOpenGL];
    [self setupOpenGL];
    [self initializeModules];

    // Rebind/update one more time.
    [self rebindOpenGLDrawableIfPossible];
    [self updateViewportUsingBackingSizeAutoPhysicsReset];
}

// Update viewport/projection using backing (pixel) size.
// If resetPhysics is YES, re-initialises physics bounds (which resets ball position as per existing behaviour).
- (void)updateViewportUsingBackingSizeResetPhysics:(BOOL)resetPhysics {
    if (!_glContext || !_renderer) return;
    [_glContext makeCurrentContext];
    [_glContext update];

    int pixelW = 0, pixelH = 0;
    if (![self getExpectedBackingPixelSizeW:&pixelW h:&pixelH]) return;

    float wallX, wallZ, floorY;
    _renderer->SetViewport(pixelW, pixelH, wallX, wallZ, floorY);
    _cachedBounds = NSMakeSize(pixelW, pixelH);

    if (resetPhysics && _physics) {
        _physics->Initialize(wallX, wallZ, floorY);
    }
}

// Update viewport, and only reset physics if the newly computed world bounds differ from current physics bounds.
// This lets us "settle" after wake/screen changes without needlessly restarting the ball.
- (void)updateViewportUsingBackingSizeAutoPhysicsReset {
    if (!_glContext || !_renderer) return;
    [_glContext makeCurrentContext];
    [_glContext update];

    int pixelW = 0, pixelH = 0;
    if (![self getExpectedBackingPixelSizeW:&pixelW h:&pixelH]) return;

    float wallX, wallZ, floorY;
    _renderer->SetViewport(pixelW, pixelH, wallX, wallZ, floorY);
    _cachedBounds = NSMakeSize(pixelW, pixelH);

    if (_physics) {
        const float eps = 0.01f;
        const float curWallX = _physics->GetWallX();
        const float curWallZ = _physics->GetWallZ();
        const float curFloorY = _physics->GetFloorY();
        const bool boundsDiffer =
            fabsf(curWallX - wallX) > eps ||
            fabsf(curWallZ - wallZ) > eps ||
            fabsf(curFloorY - floorY) > eps;
        if (boundsDiffer) {
            _physics->Initialize(wallX, wallZ, floorY);
        }
    }
}

// Same as updateViewportUsingBackingSizeAutoPhysicsReset but without the expensive [_glContext update].
// Use this for per-frame settling nudges where the view isn't actually moving/resizing.
- (void)updateViewportUsingBackingSizeAutoPhysicsReset_NoContextUpdate {
    if (!_glContext || !_renderer) return;
    [_glContext makeCurrentContext];

    int pixelW = 0, pixelH = 0;
    if (![self getExpectedBackingPixelSizeW:&pixelW h:&pixelH]) return;

    float wallX, wallZ, floorY;
    _renderer->SetViewport(pixelW, pixelH, wallX, wallZ, floorY);
    _cachedBounds = NSMakeSize(pixelW, pixelH);

    if (_physics) {
        const float eps = 0.01f;
        const float curWallX = _physics->GetWallX();
        const float curWallZ = _physics->GetWallZ();
        const float curFloorY = _physics->GetFloorY();
        const bool boundsDiffer =
            fabsf(curWallX - wallX) > eps ||
            fabsf(curWallZ - wallZ) > eps ||
            fabsf(curFloorY - floorY) > eps;
        if (boundsDiffer) {
            _physics->Initialize(wallX, wallZ, floorY);
        }
    }
}

// Wake notification handler (screen/display state can be transient for a short period).
- (void)workspaceDidWake:(NSNotification*)note {
    // After wake, the display pipeline can report transient drawable sizes briefly.
    // Defer animation until the drawable size/viewport stabilises.
    if (_platform) {
        _awaitingStableDrawable = YES;
        _stableDrawableFrames = 0;
        _lastObservedDrawablePixels = NSMakeSize(0, 0);
        _drawableSettleDeadline = _platform->GetHighResolutionTime() + 3.0;
        _didAttemptGLRecovery = NO;
        _nextSettleNudgeTime = 0.0;
        _didFullRebindThisSettle = NO;
    }
}

// Display configuration changed (KVM switches, monitor added/removed, DPI mode changes, etc.)
- (void)screenParametersChanged:(NSNotification*)note {
    if (_platform) {
        _awaitingStableDrawable = YES;
        _stableDrawableFrames = 0;
        _lastObservedDrawablePixels = NSMakeSize(0, 0);
        _drawableSettleDeadline = _platform->GetHighResolutionTime() + 3.0;
        _didAttemptGLRecovery = NO;
        _nextSettleNudgeTime = 0.0;
        _didFullRebindThisSettle = NO;
    }
}

+ (void)initialize {
    // Class initialized
}

+ (Class)class {
    return [super class];
}

- (instancetype)initWithFrame:(NSRect)frame isPreview:(BOOL)isPreview {
    self = [super initWithFrame:frame isPreview:isPreview];
    if (self) {
        // CRITICAL: Clean up any existing resources first (in case view is reused)
        // This prevents resource leaks if initWithFrame is called multiple times
        [self cleanupAllResources];
        
        _physics = nullptr;
        _renderer = nullptr;
        _platform = nullptr;
        _config = nullptr;
        _renderConfig = nullptr;
        _glContext = nil;
        _glPixelFormat = nil;
        _prevTime = 0.0;
        _fullscreenTimer = nil;
        _isAnimating = NO;  // Start with animation stopped
        _cachedIsPreview = isPreview;  // Cache isPreview
        _awaitingStableDrawable = NO;
        _lastObservedDrawablePixels = NSMakeSize(0, 0);
        _stableDrawableFrames = 0;
        _drawableSettleDeadline = 0.0;
        _didAttemptGLRecovery = NO;
        _ignoreDrawableSizeQuery = NO;
        _mismatchFrames = 0;
        _nextSettleNudgeTime = 0.0;
        _didFullRebindThisSettle = NO;
        
        [self setAnimationTimeInterval:1.0/120.0];  // 120 FPS
        
        // Initialize platform
        _platform = new MacPlatform();
        
        // Load configuration
        _config = new BoingConfig();
        *_config = _platform->LoadConfig();
        
        // Enable sounds immediately for fullscreen instances (not preview)
        // This ensures sounds are ready before startAnimation() is called
        // startAnimation() may be delayed, but sounds can play immediately
        if (!isPreview && _platform) {
            _platform->EnableSounds();
        }
        
        // Setup OpenGL
        [self setupOpenGL];
        
        // Initialize core modules
        [self initializeModules];
        
        // Initialize cached bounds for thread-safe access
        NSRect bounds = [self bounds];
        _cachedBounds = bounds.size;
        
        // Register for macOS screensaver stop notifications
        // Use DistributedNotificationCenter for cross-process notifications (full-screen mode)
        // But only register if NOT in preview mode to avoid issues with System Settings pane
        // See GPTInfo.md for details on macOS screensaver lifecycle quirks
        if (!isPreview) {
            [[NSDistributedNotificationCenter defaultCenter] addObserver:self
                                                                 selector:@selector(screensaverWillStop:)
                                                                     name:@"com.apple.screensaver.willstop"
                                                                   object:nil];
            [[NSDistributedNotificationCenter defaultCenter] addObserver:self
                                                                 selector:@selector(screensaverDidStop:)
                                                                     name:@"com.apple.screensaver.didstop"
                                                                   object:nil];
        }

        // Listen for system wake events. After wake, macOS sometimes reports the wrong drawable size briefly.
        if (!isPreview) {
            [[[NSWorkspace sharedWorkspace] notificationCenter] addObserver:self
                                                                   selector:@selector(workspaceDidWake:)
                                                                       name:NSWorkspaceDidWakeNotification
                                                                     object:nil];
        }

        // Listen for display configuration changes (KVM switches are effectively this).
        if (!isPreview) {
            [[NSNotificationCenter defaultCenter] addObserver:self
                                                     selector:@selector(screenParametersChanged:)
                                                         name:NSApplicationDidChangeScreenParametersNotification
                                                                   object:nil];
        }
    }
    return self;
}

- (void)dealloc {
    // Unregister from notifications (only if we registered, which is only in full-screen mode)
    if (![self isPreview]) {
        [[NSDistributedNotificationCenter defaultCenter] removeObserver:self];
    }

    // Unregister wake notifications
    [[[NSWorkspace sharedWorkspace] notificationCenter] removeObserver:self];

    // Unregister display configuration notifications
    [[NSNotificationCenter defaultCenter] removeObserver:self
                                                    name:NSApplicationDidChangeScreenParametersNotification
                                                  object:nil];
    
    // Stop animation and sounds immediately
    _isAnimating = NO;
    
    // Disable and stop all sounds before cleanup
    if (_platform) {
        _platform->DisableSounds();
    }
    
    // Invalidate timer
    if (_fullscreenTimer) {
        [_fullscreenTimer invalidate];
        _fullscreenTimer = nil;
    }
    
    // CRITICAL: Clean up OpenGL resources BEFORE releasing the context
    // The renderer needs a valid OpenGL context to delete textures, etc.
    if (_renderer && _glContext) {
        [_glContext makeCurrentContext];
        _renderer->Cleanup();  // Explicitly clean up OpenGL resources while context is valid
        
        // Flush any pending OpenGL commands before releasing context
        glFlush();
        
        // Clear the current context before releasing it
        [NSOpenGLContext clearCurrentContext];
    }
    
    // Now safe to delete the renderer (destructor won't try to delete OpenGL resources)
    if (_renderer) {
        delete _renderer;
        _renderer = nullptr;
    }
    
    // Finally, release the OpenGL context
    [self cleanupOpenGL];
    if (_physics) {
        delete _physics;
        _physics = nullptr;
    }
    if (_renderConfig) {
        delete _renderConfig;
        _renderConfig = nullptr;
    }
    if (_config) {
        delete _config;
        _config = nullptr;
    }
    if (_platform) {
        delete _platform;
        _platform = nullptr;
    }
    
    [super dealloc];
}

- (void)setupOpenGL {
    // Clean up any existing OpenGL resources first (defensive)
    if (_glContext) {
        if ([NSOpenGLContext currentContext] == _glContext) {
            [NSOpenGLContext clearCurrentContext];
        }
        [_glContext clearDrawable];
        [_glContext release];
        _glContext = nil;
    }
    if (_glPixelFormat) {
        [_glPixelFormat release];
        _glPixelFormat = nil;
    }
    
    // OpenGL pixel format attributes
    NSOpenGLPixelFormatAttribute attrs[] = {
        NSOpenGLPFAAccelerated,
        NSOpenGLPFADoubleBuffer,
        NSOpenGLPFAColorSize, 24,
        NSOpenGLPFADepthSize, 24,
        NSOpenGLPFAMultisample,
        NSOpenGLPFASampleBuffers, 1,
        NSOpenGLPFASamples, 4,
        0
    };
    
    _glPixelFormat = [[NSOpenGLPixelFormat alloc] initWithAttributes:attrs];
    if (!_glPixelFormat) {
        // Fallback without multisampling
        NSOpenGLPixelFormatAttribute fallbackAttrs[] = {
            NSOpenGLPFAAccelerated,
            NSOpenGLPFADoubleBuffer,
            NSOpenGLPFAColorSize, 24,
            NSOpenGLPFADepthSize, 24,
            0
        };
        _glPixelFormat = [[NSOpenGLPixelFormat alloc] initWithAttributes:fallbackAttrs];
    }
    
    _glContext = [[NSOpenGLContext alloc] initWithFormat:_glPixelFormat shareContext:nil];
    [_glContext setView:self];
    [_glContext makeCurrentContext];
    
    // Cache the CGL context for thread-safe access from CVDisplayLink callback
    _cachedCGLContext = [_glContext CGLContextObj];
    
    // Enable vsync
    GLint swapInt = 1;
    [_glContext setValues:&swapInt forParameter:NSOpenGLCPSwapInterval];
}

- (void)initializeModules {
    // Clean up any existing modules first (defensive)
    if (_renderer && _glContext) {
        [_glContext makeCurrentContext];
        _renderer->Cleanup();
        [NSOpenGLContext clearCurrentContext];
        delete _renderer;
        _renderer = nullptr;
    }
    if (_physics) {
        delete _physics;
        _physics = nullptr;
    }
    if (_renderConfig) {
        delete _renderConfig;
        _renderConfig = nullptr;
    }
    
    [_glContext makeCurrentContext];
    
    // Use backing (pixel) size for OpenGL viewport/projection.
    int pixelW = 0, pixelH = 0;
    if (![self getExpectedBackingPixelSizeW:&pixelW h:&pixelH]) {
        pixelW = 1;
        pixelH = 1;
    }
    
    // Initialize renderer
    _renderer = new BoingRenderer();
    _renderer->Initialize(pixelW, pixelH);
    
    // Get world bounds from renderer
    float wallX, wallZ, floorY;
    _renderer->SetViewport(pixelW, pixelH,
                          wallX, wallZ, floorY);
    
    // Initialize physics
    _physics = new BoingPhysics();
    _physics->Initialize(wallX, wallZ, floorY);
    _physics->SetTimeScale(0.5f);  // Half speed for classic look
    
    // Setup render config
    _renderConfig = new RenderConfig();
    _renderConfig->showFloorShadow = _config->enableFloorShadow;
    _renderConfig->showWallShadow = _config->enableWallShadow;
    _renderConfig->showGrid = _config->enableGrid;
    _renderConfig->smoothGeometry = _config->smoothGeometry;
    _renderConfig->ballLightingEnabled = _config->enableBallLighting;
    _renderConfig->showFPS = _config->showFPS;
    _config->GetBackgroundColorFloat(
        _renderConfig->backgroundColor[0],
        _renderConfig->backgroundColor[1],
        _renderConfig->backgroundColor[2]
    );
    
    _prevTime = _platform->GetHighResolutionTime();
}

- (void)cleanupAllResources {
    // Stop animation first
    _isAnimating = NO;
    
    // Invalidate timers
    if (_fullscreenTimer) {
        [_fullscreenTimer invalidate];
        _fullscreenTimer = nil;
    }
    
    // Disable sounds
    if (_platform) {
        _platform->DisableSounds();
    }
    
    // Clean up OpenGL resources BEFORE releasing context
    if (_renderer && _glContext) {
        [_glContext makeCurrentContext];
        _renderer->Cleanup();
        glFlush();
        [NSOpenGLContext clearCurrentContext];
    }
    
    // Delete C++ objects
    if (_renderer) {
        delete _renderer;
        _renderer = nullptr;
    }
    if (_physics) {
        delete _physics;
        _physics = nullptr;
    }
    if (_renderConfig) {
        delete _renderConfig;
        _renderConfig = nullptr;
    }
    if (_config) {
        delete _config;
        _config = nullptr;
    }
    if (_platform) {
        delete _platform;
        _platform = nullptr;
    }
    
    // Clean up OpenGL context
    [self cleanupOpenGL];
}

- (void)cleanupOpenGL {
    if (_glContext) {
        // Ensure context is not current before releasing
        if ([NSOpenGLContext currentContext] == _glContext) {
            [NSOpenGLContext clearCurrentContext];
        }
        [_glContext clearDrawable];
        [_glContext release];
        _glContext = nil;
        _cachedCGLContext = nil;  // Clear cached CGL context reference
    }
    if (_glPixelFormat) {
        [_glPixelFormat release];
        _glPixelFormat = nil;
    }
}

- (void)setFrameSize:(NSSize)newSize {
    [super setFrameSize:newSize];
    
    // Use a fresh drawable binding when sizing changes.
    [self rebindOpenGLDrawableIfPossible];
    [self updateViewportUsingBackingSizeResetPhysics:YES];
}

- (BOOL)wantsLayer {
    return NO;  // Critical: Don't use layer-backing with OpenGL
}

- (BOOL)isOpaque {
    return YES;
}

- (void)viewWillMoveToWindow:(NSWindow *)newWindow {
    [super viewWillMoveToWindow:newWindow];
    // Cleanup handled by stopAnimation and dealloc
}

- (void)viewDidMoveToWindow {
    [super viewDidMoveToWindow];
    
    // Set ourselves as window delegate to detect when window resigns key (backup cleanup)
    if (self.window && self.window.delegate != self) {
        self.window.delegate = self;
    }
    
    if (self.window && _glContext) {
        // Critical: update context when view moves to new window/screen.
        // Also rebind drawable to avoid "first run wrong drawable" issues.
        [self rebindOpenGLDrawableIfPossible];
        [self updateViewportUsingBackingSizeResetPhysics:YES];
        
        // For full-screen mode, startAnimation is never called by the system
        // so we need to start our timer here
        // IMPORTANT: Always invalidate existing timer first to prevent multiple timers
        if (_fullscreenTimer) {
            [_fullscreenTimer invalidate];
            _fullscreenTimer = nil;
        }
        
        if (![self isPreview] && _physics && _platform) {
            _prevTime = _platform->GetHighResolutionTime();
            _isAnimating = YES;  // Mark animation as active
            
            // Use 120 FPS timer for better performance
            // Use common modes to ensure timer fires even during UI events
            _fullscreenTimer = [NSTimer timerWithTimeInterval:1.0/120.0
                                                       target:self
                                                     selector:@selector(timerFired:)
                                                     userInfo:nil
                                                      repeats:YES];
            [[NSRunLoop currentRunLoop] addTimer:_fullscreenTimer forMode:NSRunLoopCommonModes];
        }
    }
}

- (void)removeFromSuperview {
    // Cleanup handled by stopAnimation and dealloc
    // HEAVY-HANDED FIX: Also exit when view is removed (catches wallpaper instances that don't call stopAnimation)
    if (![self isPreview]) {
        os_log(getLog(), "removeFromSuperview - forcing legacyScreenSaver process exit (macOS 14+ workaround)");
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.1 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            exit(0);
        });
    }
    [super removeFromSuperview];
}

- (void)startAnimation {
    [super startAnimation];
    
    _isAnimating = YES;  // Mark animation as active

    // Reload config when animation starts (respects config setting)
    if (_platform && _config) {
        *_config = _platform->LoadConfig();
    }
    
    // Enable sounds when animation starts (if not in preview)
    // This ensures sounds are enabled when the screensaver starts
    // IMPORTANT: Do this AFTER loading config so config is up-to-date
    // Note: Sounds are also enabled in init for fullscreen instances, but
    // calling EnableSounds() here is idempotent and ensures sounds stay enabled
    if (![self isPreview] && _platform) {
        _platform->EnableSounds();
    }
    
    if (_physics && _platform) {
        _prevTime = _platform->GetHighResolutionTime();
    }
    
    // Ensure context is properly set up
    if (_glContext) {
        [self rebindOpenGLDrawableIfPossible];
        [self updateViewportUsingBackingSizeAutoPhysicsReset];
    }

    // Gate animation until the drawable/viewport stabilises (prevents bottom-left “first frames” glitches).
    if (![self isPreview] && _platform) {
        // Don’t shorten an existing (wake-driven) deadline if present.
        const double now = _platform->GetHighResolutionTime();
        if (!_awaitingStableDrawable) {
            _awaitingStableDrawable = YES;
            _stableDrawableFrames = 0;
            _lastObservedDrawablePixels = NSMakeSize(0, 0);
            _drawableSettleDeadline = now + 1.5;
            _nextSettleNudgeTime = 0.0;
            _didFullRebindThisSettle = NO;
        } else if (_drawableSettleDeadline <= 0.0) {
            _drawableSettleDeadline = now + 3.0;
        }
    }
    
    // For full-screen mode, we need to explicitly create a timer
    // Preview mode uses ScreenSaverView's automatic animation
    // IMPORTANT: Always invalidate existing timer first to prevent multiple timers
    if (_fullscreenTimer) {
        [_fullscreenTimer invalidate];
        _fullscreenTimer = nil;
    }
    
    if (![self isPreview]) {
        // Use 120 FPS timer for better performance
        // Use common modes to ensure timer fires even during UI events
        _fullscreenTimer = [NSTimer timerWithTimeInterval:1.0/120.0
                                                   target:self
                                                 selector:@selector(timerFired:)
                                                 userInfo:nil
                                                  repeats:YES];
            [[NSRunLoop currentRunLoop] addTimer:_fullscreenTimer forMode:NSRunLoopCommonModes];
        }
}

- (void)stopAnimation {
    [super stopAnimation];
    
    // Mark animation as stopped to prevent any new sounds
    _isAnimating = NO;
    
    // Disable sounds at platform level
    if (_platform) {
        _platform->DisableSounds();
    }
    
    // Invalidate timers
    if (_fullscreenTimer) {
        [_fullscreenTimer invalidate];
        _fullscreenTimer = nil;
    }
    
    // HEAVY-HANDED FIX for macOS 14+ (Sonoma) legacyScreenSaver memory leak
    // Also exit from stopAnimation as backup (wallpaper instances might not receive willStop)
    // See: https://github.com/AerialScreensaver/ScreenSaverMinimal
    // Only do this for full-screen mode, NOT preview mode (which runs in System Settings)
    if (![self isPreview]) {
        os_log(getLog(), "stopAnimation called - forcing legacyScreenSaver process exit (macOS 14+ workaround)");
        // Give a brief moment for cleanup, then exit
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.1 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            exit(0);
        });
    }
}

// Handle macOS screensaver stop notifications
// These are called by the system when the screensaver is about to stop
// More reliable than stopAnimation alone - works across processes
- (void)screensaverWillStop:(NSNotification*)notification {
    _isAnimating = NO;
    if (_platform) {
        _platform->DisableSounds();
    }
    if (_fullscreenTimer) {
        [_fullscreenTimer invalidate];
        _fullscreenTimer = nil;
    }
    
    // HEAVY-HANDED FIX for macOS 14+ (Sonoma) legacyScreenSaver memory leak
    // See: https://github.com/AerialScreensaver/ScreenSaverMinimal
    // macOS Sonoma+ introduced a bug where legacyScreenSaver.appex doesn't properly
    // send stopAnimation messages or destroy instances, leading to memory accumulation.
    // The only known workaround is to force the entire legacyScreenSaver process to exit.
    // This is "heavy handed" but necessary until Apple fixes the underlying issue.
    // Only do this for full-screen mode, NOT preview mode (which runs in System Settings)
    if (![self isPreview]) {
        os_log(getLog(), "Forcing legacyScreenSaver process exit to prevent memory leak (macOS 14+ workaround)");
        // Give a brief moment for cleanup, then exit
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.1 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            exit(0);
        });
    }
}

- (void)screensaverDidStop:(NSNotification*)notification {
    // Final cleanup - stopAnimation should have already been called
    _isAnimating = NO;
    if (_platform) {
        _platform->DisableSounds();
    }
}

#pragma mark - NSWindowDelegate

// Detect when window resigns key status (e.g., lock screen appears)
// screensaverWillStop should handle this, but this is a backup
- (void)windowDidResignKey:(NSNotification*)notification {
    _isAnimating = NO;
    if (_platform) {
        _platform->DisableSounds();
    }
    if (_fullscreenTimer) {
        [_fullscreenTimer invalidate];
        _fullscreenTimer = nil;
    }
    
    // HEAVY-HANDED FIX: Also exit when window resigns key (catches wallpaper instances)
    // Wallpaper instances might not receive willStop or stopAnimation
    if (![self isPreview]) {
        os_log(getLog(), "windowDidResignKey - forcing legacyScreenSaver process exit (macOS 14+ workaround)");
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.1 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            exit(0);
        });
    }
}

- (void)drawRect:(NSRect)rect {
    // Render current frame for both preview and full-screen modes
    // animateOneFrame (called by the timer) handles physics updates
    [self renderFrame];
}

- (void)renderFrame {
    if (!_physics || !_renderer || !_platform || !_glContext) {
        return;
    }
    
    [_glContext makeCurrentContext];
    // NOTE: Do NOT call update() here - it's expensive and only needed when view moves to new window
    // update() is already called in viewDidMoveToWindow and setFrameSize
    
    int expectedW = 0, expectedH = 0;
    if (![self getExpectedBackingPixelSizeW:&expectedW h:&expectedH]) {
        expectedW = 1;
        expectedH = 1;
    }

    // Helper to query the actual drawable backing size.
    // Note: we've observed kCGLNoError with dims={0,0} (no surface bound yet), which should be treated as failure.
    auto queryDrawableOnce = [&](int& outW, int& outH, CGLError& outErr) -> bool {
        if (!_glContext) { outErr = kCGLBadContext; return false; }
        CGLContextObj cgl = [_glContext CGLContextObj];
        if (!cgl) { outErr = kCGLBadContext; return false; }
        GLint dims[2] = {0, 0};
        outErr = CGLGetParameter(cgl, kCGLCPSurfaceBackingSize, dims);
        if (outErr != kCGLNoError) return false;
        if (dims[0] <= 0 || dims[1] <= 0) return false;
        outW = (int)dims[0];
        outH = (int)dims[1];
        return true;
    };

    int drawableW = 0, drawableH = 0;
    BOOL haveDrawableSize = NO;
    CGLError drawableErr = (CGLError)-999; // sentinel
    
    // If we've already determined drawable size queries are unreliable for this instance/run,
    // don't keep calling into CGL for backing size (it will just return 0x0 forever and cause thrash).
    if (_ignoreDrawableSizeQuery && ![self isPreview]) {
        drawableW = expectedW;
        drawableH = expectedH;
        haveDrawableSize = YES;
        drawableErr = kCGLNoError;
    } else if (_awaitingStableDrawable && ![self isPreview]) {
        haveDrawableSize = queryDrawableOnce(drawableW, drawableH, drawableErr) ? YES : NO;
        // If still unknown, keep 0×0; the settle loop will keep trying to rebind/update.
    } else {
        // Normal path: try a few ways to get a valid drawable size before rendering.
        haveDrawableSize = queryDrawableOnce(drawableW, drawableH, drawableErr) ? YES : NO;
        if (!haveDrawableSize) {
            [_glContext update];
            haveDrawableSize = queryDrawableOnce(drawableW, drawableH, drawableErr) ? YES : NO;
        }
        if (!haveDrawableSize) {
            [self rebindOpenGLDrawableIfPossible];
            haveDrawableSize = queryDrawableOnce(drawableW, drawableH, drawableErr) ? YES : NO;
        }
    if (!haveDrawableSize) {
            if (! [self isPreview]) {
            if (!_awaitingStableDrawable) {
                    _awaitingStableDrawable = YES;
                    _stableDrawableFrames = 0;
                    _lastObservedDrawablePixels = NSMakeSize(0, 0);
                    _drawableSettleDeadline = _platform->GetHighResolutionTime() + 3.0;
                    _didAttemptGLRecovery = NO;
                }
                return;
            }
            // Preview fallback: best effort.
            drawableW = expectedW;
            drawableH = expectedH;
            haveDrawableSize = YES;
        }
    }

    // While the drawable is settling (esp. immediately after wake), keep rebinding/updating viewport,
    // and keep trying until stable. Important: do NOT render only blank frames here.
    // We previously drew black while settling, but if macOS never reports a valid drawable backing
    // size (kCGLNoError + dims={0,0}), that results in a permanent black screen even though the
    // OpenGL surface may still be drawable. Instead, freeze physics but continue rendering.
    if (_awaitingStableDrawable && ![self isPreview]) {
        GLint currentViewport[4] = {0, 0, 0, 0};
        glGetIntegerv(GL_VIEWPORT, currentViewport);
        const int glW = (int)currentViewport[2];
        const int glH = (int)currentViewport[3];

        // If we can query the drawable size, require full agreement:
        //   expected == drawable == glViewport
        // If we CANNOT query the drawable size (kCGLNoError + dims={0,0}), fall back to:
        //   expected == glViewport
        // This avoids getting stuck in settle mode forever on macOS hosts that refuse to report
        // a surface backing size even while the OpenGL surface is clearly drawable.
        const bool drawableMatchesExpected = (haveDrawableSize && drawableW == expectedW && drawableH == expectedH);
        const bool viewportMatchesDrawable = (haveDrawableSize && glW == drawableW && glH == drawableH);
        const bool viewportMatchesExpected = (glW == expectedW && glH == expectedH);

        const int observedW = haveDrawableSize ? drawableW : expectedW;
        const int observedH = haveDrawableSize ? drawableH : expectedH;
        const bool sameAsLast =
            ((int)_lastObservedDrawablePixels.width == observedW &&
             (int)_lastObservedDrawablePixels.height == observedH);

        const bool stableThisFrame =
            haveDrawableSize ? (drawableMatchesExpected && viewportMatchesDrawable)
                             : viewportMatchesExpected;

        if (sameAsLast && stableThisFrame) {
            _stableDrawableFrames++;
        } else {
            _stableDrawableFrames = 0;
            _lastObservedDrawablePixels = NSMakeSize(observedW, observedH);
        }

        // If the host has created a window that isn't actually fullscreen on its claimed screen yet,
        // try to nudge it. This can happen transiently (we've seen ultrawide screenId with retina-sized winFrame).
        if (self.window && self.window.screen) {
            const NSRect wf = [self.window frame];
            const NSRect sf = [self.window.screen frame];
            const CGFloat eps = 1.0;
            const BOOL windowMatchesScreen =
                (fabs(wf.size.width - sf.size.width) < eps) &&
                (fabs(wf.size.height - sf.size.height) < eps);
            if (!windowMatchesScreen) {
                [self.window setFrame:sf display:YES];
            }
        }

        // Nudge drawable/viewport while we wait (throttled to avoid startup stutter).
        const double nowForNudge = _platform->GetHighResolutionTime();
        if (_nextSettleNudgeTime <= 0.0 || nowForNudge >= _nextSettleNudgeTime) {
            _nextSettleNudgeTime = nowForNudge + 0.25; // 4Hz is plenty for settling

            if (!_didFullRebindThisSettle) {
                [self rebindOpenGLDrawableIfPossible]; // clearDrawable + setView + update
                _didFullRebindThisSettle = YES;
            } else {
                // Lightweight update (no clearDrawable / setView)
                [_glContext update];
            }
            [self updateViewportUsingBackingSizeAutoPhysicsReset_NoContextUpdate];
        }

        const double now = _platform->GetHighResolutionTime();
        if (_stableDrawableFrames >= 8) {
            // CRITICAL: Re-check viewport one final time before exiting settle mode.
            // If the viewport doesn't match expected, something went wrong and we should NOT exit.
            GLint finalViewport[4] = {0, 0, 0, 0};
            glGetIntegerv(GL_VIEWPORT, finalViewport);
            const int finalGlW = (int)finalViewport[2];
            const int finalGlH = (int)finalViewport[3];
            const bool finalViewportMatches = (finalGlW == expectedW && finalGlH == expectedH);
            
            if (!finalViewportMatches) {
                // Viewport is wrong - don't exit settle mode, reset counter.
                _stableDrawableFrames = 0;
                _lastObservedDrawablePixels = NSMakeSize(0, 0);
                // Force a viewport update on next nudge.
                _nextSettleNudgeTime = 0.0;
                _didFullRebindThisSettle = NO;
            } else {
                // If we never managed to query a drawable size during settling but the viewport was stable and
                // we were able to render, treat drawable queries as unreliable for this instance/run.
                if (!haveDrawableSize && !_ignoreDrawableSizeQuery) {
                    _ignoreDrawableSizeQuery = YES;
                }
                _awaitingStableDrawable = NO;
                _nextSettleNudgeTime = 0.0;
                _didFullRebindThisSettle = NO;
            }
        } else if (_drawableSettleDeadline > 0.0 && now > _drawableSettleDeadline) {
            // Timed out: first try a one-time GL recovery (rebuild context/modules).
            if (!_didAttemptGLRecovery) {
                [self attemptGLRecoveryOnce];
                // Give it a bit more time after recovery.
                _drawableSettleDeadline = now + 2.0;
                _stableDrawableFrames = 0;
                _lastObservedDrawablePixels = NSMakeSize(0, 0);
            } else {
                // Still not stable after recovery – force the screensaver host process to restart.
                // This is heavy-handed but preferable to rendering incorrectly forever.
                os_log(getLog(), "Drawable never stabilised after wake; exiting to force restart");
                exit(0);
            }
        }

        // Render a frame (without advancing physics) so we never get stuck showing black.
        // The physics update is gated in animateOneFrame/animateAndRenderFrame while settling.
        _renderer->RenderFrame(*_physics, *_renderConfig, 0.0f);
        [_glContext flushBuffer];
        return;
    }

    // If pixel size changed, update viewport AND reinit physics bounds (matches existing behaviour).
    // If pixel size is the same but the GL viewport has drifted (can happen between runs),
    // re-apply the viewport/projection WITHOUT resetting physics.
    const int cachedW = (int)_cachedBounds.width;
    const int cachedH = (int)_cachedBounds.height;

    GLint currentViewport[4] = {0, 0, 0, 0};
    glGetIntegerv(GL_VIEWPORT, currentViewport);
    const int glW = (int)currentViewport[2];
    const int glH = (int)currentViewport[3];

    const bool pixelSizeChanged = (expectedW != cachedW || expectedH != cachedH);
    const bool glViewportMismatch = (glW != drawableW || glH != drawableH);
    const bool drawableWrong = (drawableW != expectedW || drawableH != expectedH);

    // If we detect persistent mismatch during normal rendering, force a settle cycle.
    // This makes the fix self-healing mid-session (wake/KVM flips can happen while saver isn’t running).
    if ((drawableWrong || glViewportMismatch) && ![self isPreview]) {
        _mismatchFrames++;
    } else {
        _mismatchFrames = 0;
    }

    if (! [self isPreview] && _mismatchFrames >= 5) {
        _awaitingStableDrawable = YES;
        _stableDrawableFrames = 0;
        _lastObservedDrawablePixels = NSMakeSize(0, 0);
        _drawableSettleDeadline = _platform->GetHighResolutionTime() + 3.0;
        return;
    }

    if (drawableWrong) {
        // Bound to the wrong drawable (common with KVM switches / wake). Go back into settle mode.
        _awaitingStableDrawable = YES;
        _stableDrawableFrames = 0;
        _lastObservedDrawablePixels = NSMakeSize(0, 0);
        _drawableSettleDeadline = _platform->GetHighResolutionTime() + 3.0;
        return;
    } else if (pixelSizeChanged) {
        [self updateViewportUsingBackingSizeAutoPhysicsReset];
    } else if (glViewportMismatch) {
        // Drawable might be stale; do a lightweight rebind, then set viewport without resetting physics.
        [self rebindOpenGLDrawableIfPossible];
        [self updateViewportUsingBackingSizeAutoPhysicsReset];
    }
    
    // Calculate delta time for FPS display
    double currentTime = _platform->GetHighResolutionTime();
    float dt = (float)(currentTime - _prevTime);
    if (dt <= 0.0f || dt > 0.1f) dt = 1.0f / 120.0f;  // Default to 120 FPS if invalid
    _prevTime = currentTime;
    
    // Render
    _renderer->RenderFrame(*_physics, *_renderConfig, dt);
    
    // flushBuffer handles the swap - no need for glFlush() which forces immediate execution
    // and can hurt performance. The swap buffer mechanism handles synchronization.
    [_glContext flushBuffer];
}

- (NSTimeInterval)animationTimeInterval {
    return 1.0/120.0;  // 120 FPS for better performance
}

- (BOOL)isAnimating {
    return YES;
}

// Timer callback for full-screen animation
- (void)timerFired:(NSTimer*)timer {
    // For fullscreen mode, render directly for better performance
    // This avoids the overhead of setNeedsDisplay -> drawRect -> renderFrame
    if (![self isPreview]) {
        [self animateAndRenderFrame];
    } else {
        [self animateOneFrame];
    }
}

- (void)animateOneFrame {
    // Check if animation is still active - if not, don't do anything
    if (!_isAnimating) {
        return;
    }

    // If we’re waiting for a stable drawable, still advance physics.
    // We now exit settle mode based on viewport stability when drawable size queries are unavailable,
    // and keeping physics moving avoids the “static ball” symptom.
    
    // Check if window still exists and is visible
    NSWindow* window = [self window];
    if (window == nil || ![window isVisible]) {
        // Window is gone or not visible - stop everything
        _isAnimating = NO;
        if (_platform) {
            _platform->DisableSounds();
        }
        if (_fullscreenTimer) {
            [_fullscreenTimer invalidate];
            _fullscreenTimer = nil;
        }
        return;
    }
    
    if (!_physics || !_renderer || !_platform || !_glContext) {
        return;
    }
    
    // Calculate delta time
    double currentTime = _platform->GetHighResolutionTime();
    float dt = (float)(currentTime - _prevTime);
    if (dt <= 0.0f || dt > 0.1f) dt = 1.0f / 60.0f;  // Cap delta time
    _prevTime = currentTime;
    
    // Check for collisions before update (for sound)
    bool hadFloorCollision = _physics->DidFloorCollision();
    bool hadWallCollision = _physics->DidWallCollision();
    
    // Update physics only - rendering is handled by drawRect via setNeedsDisplay
    _physics->Update(dt);
    
    // Play sounds for new collisions ONLY if:
    // 1. Animation is still active
    // 2. Sound is enabled in config
    // 3. NOT in preview mode (preview shouldn't play sounds)
    // 4. Window is visible (for full-screen mode, we don't require key/main because
    //    screensaver windows might not always be key/main, especially on startup)
    // This defensive check ensures we don't play sounds if the window isn't visible
    BOOL shouldPlaySound = _isAnimating && _config->enableSound && ![self isPreview] && 
                           !_awaitingStableDrawable &&
                           [window isVisible];
    
    if (shouldPlaySound) {
        if (_physics->DidFloorCollision() && !hadFloorCollision) {
            _platform->PlaySound(SoundType::FloorBounce);
        }
        if (_physics->DidWallCollision() && !hadWallCollision) {
            _platform->PlaySound(SoundType::WallHit);
        }
    }
    
    // Request redraw - this triggers drawRect on the main thread
    [self setNeedsDisplay:YES];
}

// Optimized animation and rendering for fullscreen mode
// Combines physics update and rendering in one call to avoid setNeedsDisplay overhead
- (void)animateAndRenderFrame {
    // Check if animation is still active - if not, don't do anything
    if (!_isAnimating) {
        return;
    }

    // If we’re waiting for a stable drawable, still advance physics, but keep sounds off (see shouldPlaySound).
    
    // Check if window still exists and is visible
    NSWindow* window = [self window];
    if (window == nil || ![window isVisible]) {
        // Window is gone or not visible - stop everything
        _isAnimating = NO;
        if (_platform) {
            _platform->DisableSounds();
        }
        if (_fullscreenTimer) {
            [_fullscreenTimer invalidate];
            _fullscreenTimer = nil;
        }
        return;
    }
    
    if (!_physics || !_renderer || !_platform || !_glContext) {
        return;
    }
    
    // Calculate delta time
    double currentTime = _platform->GetHighResolutionTime();
    float dt = (float)(currentTime - _prevTime);
    if (dt <= 0.0f || dt > 0.1f) dt = 1.0f / 120.0f;  // Default to 120 FPS if invalid
    _prevTime = currentTime;
    
    // Check for collisions before update (for sound)
    bool hadFloorCollision = _physics->DidFloorCollision();
    bool hadWallCollision = _physics->DidWallCollision();
    
    // Update physics
    _physics->Update(dt);
    
    // Play sounds for new collisions
    BOOL shouldPlaySound = _isAnimating && _config->enableSound && ![self isPreview] && 
                           !_awaitingStableDrawable &&
                           [window isVisible];
    
    if (shouldPlaySound) {
        if (_physics->DidFloorCollision() && !hadFloorCollision) {
            _platform->PlaySound(SoundType::FloorBounce);
        }
        if (_physics->DidWallCollision() && !hadWallCollision) {
            _platform->PlaySound(SoundType::WallHit);
        }
    }
    
    // Render directly - no need for setNeedsDisplay overhead
    [self renderFrame];
}

// Called by CVDisplayLink on a separate thread
- (BOOL)hasConfigureSheet {
    return YES;
}

- (NSWindow*)configureSheet {
    if (!_configSheet) {
        // Load the configuration sheet from XIB
        NSBundle* bundle = [NSBundle bundleForClass:[self class]];
        if (![bundle loadNibNamed:@"ConfigSheet" owner:self topLevelObjects:nil]) {
            // If XIB loading fails, create programmatically
            [self createConfigSheetProgrammatically];
        }
    }
    
    if (_configSheet) {
        // Update UI with current settings
        [_floorShadowCheckbox setState:_config->enableFloorShadow ? NSControlStateValueOn : NSControlStateValueOff];
        [_wallShadowCheckbox setState:_config->enableWallShadow ? NSControlStateValueOn : NSControlStateValueOff];
        [_gridCheckbox setState:_config->enableGrid ? NSControlStateValueOn : NSControlStateValueOff];
        [_soundCheckbox setState:_config->enableSound ? NSControlStateValueOn : NSControlStateValueOff];
        [_geometryCheckbox setState:_config->smoothGeometry ? NSControlStateValueOff : NSControlStateValueOn];
        [_ballLightingCheckbox setState:_config->enableBallLighting ? NSControlStateValueOn : NSControlStateValueOff];
        [_fpsCheckbox setState:_config->showFPS ? NSControlStateValueOn : NSControlStateValueOff];
        
        NSColor* bgColor = [NSColor colorWithCalibratedRed:_config->bgColorR/255.0
                                                     green:_config->bgColorG/255.0
                                                      blue:_config->bgColorB/255.0
                                                     alpha:1.0];
        [_colorWell setColor:bgColor];
    }
    
    return _configSheet;
}

- (void)createConfigSheetProgrammatically {
    // Create window - wider to accommodate Cancel button, taller for FPS checkbox
    _configSheet = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 420, 340)
                                               styleMask:NSWindowStyleMaskTitled
                                                 backing:NSBackingStoreBuffered
                                                   defer:NO];
    [_configSheet setTitle:@"Boing Ball Screensaver Settings"];
    
    NSView* contentView = [_configSheet contentView];
    CGFloat y = 270;
    
    // Floor shadow checkbox
    _floorShadowCheckbox = [[NSButton alloc] initWithFrame:NSMakeRect(20, y, 300, 20)];
    [_floorShadowCheckbox setButtonType:NSButtonTypeSwitch];
    [_floorShadowCheckbox setTitle:@"Enable floor shadow"];
    [contentView addSubview:_floorShadowCheckbox];
    y -= 30;
    
    // Wall shadow checkbox
    _wallShadowCheckbox = [[NSButton alloc] initWithFrame:NSMakeRect(20, y, 300, 20)];
    [_wallShadowCheckbox setButtonType:NSButtonTypeSwitch];
    [_wallShadowCheckbox setTitle:@"Enable wall shadow"];
    [contentView addSubview:_wallShadowCheckbox];
    y -= 30;
    
    // Grid checkbox
    _gridCheckbox = [[NSButton alloc] initWithFrame:NSMakeRect(20, y, 300, 20)];
    [_gridCheckbox setButtonType:NSButtonTypeSwitch];
    [_gridCheckbox setTitle:@"Enable grid"];
    [contentView addSubview:_gridCheckbox];
    y -= 30;
    
    // Sound checkbox
    _soundCheckbox = [[NSButton alloc] initWithFrame:NSMakeRect(20, y, 300, 20)];
    [_soundCheckbox setButtonType:NSButtonTypeSwitch];
    [_soundCheckbox setTitle:@"Enable sound"];
    [contentView addSubview:_soundCheckbox];
    y -= 30;
    
    // Geometry checkbox
    _geometryCheckbox = [[NSButton alloc] initWithFrame:NSMakeRect(20, y, 300, 20)];
    [_geometryCheckbox setButtonType:NSButtonTypeSwitch];
    [_geometryCheckbox setTitle:@"Classic ball geometry (16×8)"];
    [contentView addSubview:_geometryCheckbox];
    y -= 30;
    
    // Ball lighting checkbox
    _ballLightingCheckbox = [[NSButton alloc] initWithFrame:NSMakeRect(20, y, 300, 20)];
    [_ballLightingCheckbox setButtonType:NSButtonTypeSwitch];
    [_ballLightingCheckbox setTitle:@"Enable ball lighting"];
    [contentView addSubview:_ballLightingCheckbox];
    y -= 30;
    
    // FPS checkbox
    _fpsCheckbox = [[NSButton alloc] initWithFrame:NSMakeRect(20, y, 300, 20)];
    [_fpsCheckbox setButtonType:NSButtonTypeSwitch];
    [_fpsCheckbox setTitle:@"Show FPS counter"];
    [contentView addSubview:_fpsCheckbox];
    y -= 30;
    
    // Color well
    NSTextField* colorLabel = [[NSTextField alloc] initWithFrame:NSMakeRect(20, y, 150, 20)];
    [colorLabel setStringValue:@"Background color:"];
    [colorLabel setBezeled:NO];
    [colorLabel setDrawsBackground:NO];
    [colorLabel setEditable:NO];
    [colorLabel setSelectable:NO];
    [contentView addSubview:colorLabel];
    
    _colorWell = [[NSColorWell alloc] initWithFrame:NSMakeRect(180, y, 60, 24)];
    [contentView addSubview:_colorWell];
    y -= 40;
    
    // Restore defaults button
    NSButton* restoreButton = [[NSButton alloc] initWithFrame:NSMakeRect(20, 20, 120, 24)];
    [restoreButton setTitle:@"Restore Defaults"];
    [restoreButton setBezelStyle:NSBezelStyleRounded];
    [restoreButton setTarget:self];
    [restoreButton setAction:@selector(restoreDefaults:)];
    [contentView addSubview:restoreButton];
    
    // OK button
    NSButton* okButton = [[NSButton alloc] initWithFrame:NSMakeRect(250, 20, 70, 24)];
    [okButton setTitle:@"OK"];
    [okButton setBezelStyle:NSBezelStyleRounded];
    [okButton setTarget:self];
    [okButton setAction:@selector(closeConfigSheet:)];
    [okButton setKeyEquivalent:@"\r"];
    [contentView addSubview:okButton];
    
    // Cancel button - wider to fit "Cancel" text
    NSButton* cancelButton = [[NSButton alloc] initWithFrame:NSMakeRect(330, 20, 80, 24)];
    [cancelButton setTitle:@"Cancel"];
    [cancelButton setBezelStyle:NSBezelStyleRounded];
    [cancelButton setTarget:self];
    [cancelButton setAction:@selector(closeConfigSheet:)];
    [cancelButton setKeyEquivalent:@"\033"];
    [contentView addSubview:cancelButton];
}

- (IBAction)closeConfigSheet:(id)sender {
    // Safety checks - ensure all required objects exist
    if (!_configSheet || !_config || !_renderConfig || !_platform) {
        // If critical objects are missing, just close the sheet
        if (_configSheet) {
            [[NSApplication sharedApplication] endSheet:_configSheet];
        }
        return;
    }
    
    // Check if OK was clicked
    if ([sender isKindOfClass:[NSButton class]]) {
        NSButton* button = (NSButton*)sender;
        if ([[button title] isEqualToString:@"OK"]) {
            // Safety checks for UI elements
            if (!_floorShadowCheckbox || !_wallShadowCheckbox || !_gridCheckbox || 
                !_soundCheckbox || !_geometryCheckbox || !_ballLightingCheckbox || 
                !_fpsCheckbox || !_colorWell) {
                // UI elements missing - close sheet without saving
                [[NSApplication sharedApplication] endSheet:_configSheet];
                return;
            }
            
            // Save settings
            _config->enableFloorShadow = ([_floorShadowCheckbox state] == NSControlStateValueOn);
            _config->enableWallShadow = ([_wallShadowCheckbox state] == NSControlStateValueOn);
            _config->enableGrid = ([_gridCheckbox state] == NSControlStateValueOn);
            _config->enableSound = ([_soundCheckbox state] == NSControlStateValueOn);
            _config->smoothGeometry = ([_geometryCheckbox state] == NSControlStateValueOff);
            _config->enableBallLighting = ([_ballLightingCheckbox state] == NSControlStateValueOn);
            _config->showFPS = ([_fpsCheckbox state] == NSControlStateValueOn);
            
            // Update sound state based on preference
            // If sound is disabled, disable sounds for this instance
            if (!_config->enableSound && _platform) {
                _platform->DisableSounds();
            } else if (_config->enableSound && _platform) {
                // Re-enable sounds if they were disabled and user wants them
                _platform->EnableSounds();
            }
            
            NSColor* color = [_colorWell color];
            if (color) {
                NSColor* rgbColor = [color colorUsingColorSpace:[NSColorSpace sRGBColorSpace]];
                if (rgbColor) {
                    _config->bgColorR = (unsigned char)([rgbColor redComponent] * 255.0);
                    _config->bgColorG = (unsigned char)([rgbColor greenComponent] * 255.0);
                    _config->bgColorB = (unsigned char)([rgbColor blueComponent] * 255.0);
                }
            }
            
            // Save to preferences
            _platform->SaveConfig(*_config);
            
            // Update render config
            _renderConfig->showFloorShadow = _config->enableFloorShadow;
            _renderConfig->showWallShadow = _config->enableWallShadow;
            _renderConfig->showGrid = _config->enableGrid;
            _renderConfig->smoothGeometry = _config->smoothGeometry;
            _renderConfig->ballLightingEnabled = _config->enableBallLighting;
            _renderConfig->showFPS = _config->showFPS;
            _config->GetBackgroundColorFloat(
                _renderConfig->backgroundColor[0],
                _renderConfig->backgroundColor[1],
                _renderConfig->backgroundColor[2]
            );
        }
    }
    
    [[NSApplication sharedApplication] endSheet:_configSheet];
}

- (IBAction)restoreDefaults:(id)sender {
    _config->RestoreDefaults();
    
    [_floorShadowCheckbox setState:NSControlStateValueOn];
    [_wallShadowCheckbox setState:NSControlStateValueOn];
    [_gridCheckbox setState:NSControlStateValueOn];
    [_soundCheckbox setState:NSControlStateValueOn];
    [_geometryCheckbox setState:NSControlStateValueOff];
    [_ballLightingCheckbox setState:NSControlStateValueOn];
    [_fpsCheckbox setState:NSControlStateValueOff];
    
    NSColor* defaultColor = [NSColor colorWithCalibratedRed:0.75 green:0.75 blue:0.75 alpha:1.0];
    [_colorWell setColor:defaultColor];
}

- (void)setShowFPS:(BOOL)showFPS {
    if (_config && _renderConfig) {
        _config->showFPS = showFPS;
        _renderConfig->showFPS = showFPS;
    }
}


@end
