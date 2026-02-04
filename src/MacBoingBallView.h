// MacBoingBallView.h — macOS ScreenSaver view implementation

#import <ScreenSaver/ScreenSaver.h>
#import <OpenGL/gl.h>
#import <OpenGL/glu.h>

class BoingPhysics;
class BoingRenderer;
class MacPlatform;
struct BoingConfig;
struct RenderConfig;

@interface MacBoingBallView : ScreenSaverView <NSWindowDelegate> {
@private
    BoingPhysics* _physics;
    BoingRenderer* _renderer;
    MacPlatform* _platform;
    BoingConfig* _config;
    RenderConfig* _renderConfig;
    
    NSOpenGLContext* _glContext;
    NSOpenGLPixelFormat* _glPixelFormat;
    
    double _prevTime;
    NSTimer* _fullscreenTimer;  // Timer for full-screen animation
    BOOL _isAnimating;  // Track if animation is active (prevents sounds after stop)
    
    // Cached values for rendering
    NSSize _cachedBounds;
    BOOL _cachedIsPreview;  // Cached isPreview state
    CGLContextObj _cachedCGLContext;  // Cached CGL context for cleanup
    
    // Drawable settling after wake / initial start (prevents “bottom-left only” first-run glitches)
    BOOL _awaitingStableDrawable;
    NSSize _lastObservedDrawablePixels;
    int _stableDrawableFrames;
    double _drawableSettleDeadline; // platform time (seconds)
    BOOL _didAttemptGLRecovery; // avoid repeated expensive rebuilds
    
    // Some macOS screensaver hosts appear to render correctly but refuse to report
    // kCGLCPSurfaceBackingSize (returns kCGLNoError with dims={0,0}). Once we observe that
    // the viewport is stable and rendering is working, stop using drawable size queries
    // to avoid settling thrash (flicker/jank).
    BOOL _ignoreDrawableSizeQuery;

    // Per-view mismatch counter (must NOT be static; we have one instance per display).
    int _mismatchFrames;
    
    // Throttle expensive "nudge" work while settling (context update / drawable rebind).
    double _nextSettleNudgeTime;
    BOOL _didFullRebindThisSettle;

    // Configuration sheet
    IBOutlet NSWindow* _configSheet;
    IBOutlet NSButton* _floorShadowCheckbox;
    IBOutlet NSButton* _wallShadowCheckbox;
    IBOutlet NSButton* _gridCheckbox;
    IBOutlet NSButton* _soundCheckbox;
    IBOutlet NSButton* _geometryCheckbox;
    IBOutlet NSButton* _ballLightingCheckbox;
    IBOutlet NSButton* _fpsCheckbox;
    IBOutlet NSColorWell* _colorWell;
}

- (IBAction)closeConfigSheet:(id)sender;
- (IBAction)restoreDefaults:(id)sender;

// Public method to enable/disable FPS counter (useful for test app)
- (void)setShowFPS:(BOOL)showFPS;

@end
