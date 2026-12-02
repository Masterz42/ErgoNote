#import <UIKit/UIKit.h>
#import <objc/runtime.h>

extern void ergonote_ios_main(void);
extern void ergonote_ios_hook_winit_view(UIView *view);

static __weak UIWindowScene *gActiveScene = nil;

UIWindow *ergonote_ios_active_window(void) {
    UIWindowScene *scene = gActiveScene;
    if (scene != nil) {
        for (UIWindow *w in scene.windows) {
            if (w.isKeyWindow) {
                return w;
            }
        }
        if (scene.windows.firstObject != nil) {
            return scene.windows.firstObject;
        }
    }
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    return UIApplication.sharedApplication.keyWindow ?: UIApplication.sharedApplication.windows.firstObject;
#pragma clang diagnostic pop
}

UIViewController *ergonote_ios_top_view_controller(void) {
    UIWindow *win = ergonote_ios_active_window();
    UIViewController *vc = win.rootViewController;
    while (vc.presentedViewController != nil && !vc.presentedViewController.isBeingDismissed) {
        vc = vc.presentedViewController;
    }
    return vc;
}

static void attachWindowToActiveScene(UIWindow *window) {
    UIWindowScene *scene = gActiveScene;
    if (window != nil && scene != nil) {
        if (window.windowScene != scene) {
            window.windowScene = scene;
        }
        CGRect bounds = scene.coordinateSpace.bounds;
        if (!CGRectEqualToRect(window.frame, bounds)) {
            window.frame = bounds;
        }
    }
}

static void attachAllWindowsToActiveScene(void) {
    UIWindowScene *scene = gActiveScene;
    if (scene == nil) {
        return;
    }
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    NSArray<UIWindow *> *windows = UIApplication.sharedApplication.windows;
#pragma clang diagnostic pop
    for (UIWindow *w in windows) {
        attachWindowToActiveScene(w);
    }
}

static void ergonote_swizzle_instance_method(Class cls, SEL origSel, SEL swizSel) {
    Method origMethod = class_getInstanceMethod(cls, origSel);
    Method swizMethod = class_getInstanceMethod(cls, swizSel);
    if (origMethod == NULL || swizMethod == NULL) {
        return;
    }
    BOOL didAdd = class_addMethod(
        cls,
        origSel,
        method_getImplementation(swizMethod),
        method_getTypeEncoding(swizMethod)
    );
    if (didAdd) {
        class_replaceMethod(
            cls,
            swizSel,
            method_getImplementation(origMethod),
            method_getTypeEncoding(origMethod)
        );
    } else {
        method_exchangeImplementations(origMethod, swizMethod);
    }
}

@interface UIWindow (ErgoNoteSceneBridge)
- (UIEdgeInsets)ergonote_safeAreaInsets;
@end

UIEdgeInsets ergonote_ios_real_safe_area_insets(UIWindow *window) {
    if (window == nil) {
        return UIEdgeInsetsZero;
    }
    return [window ergonote_safeAreaInsets];
}

@implementation UIWindow (ErgoNoteSceneBridge)

+ (void)load {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        ergonote_swizzle_instance_method(self, @selector(makeKeyAndVisible), @selector(ergonote_makeKeyAndVisible));
        ergonote_swizzle_instance_method(self, @selector(safeAreaInsets), @selector(ergonote_safeAreaInsets));
    });
}

- (void)ergonote_makeKeyAndVisible {
    attachWindowToActiveScene(self);
    [self ergonote_makeKeyAndVisible];
    if (self.rootViewController.view != nil) {
        ergonote_ios_hook_winit_view(self.rootViewController.view);
    }
}

- (UIEdgeInsets)ergonote_safeAreaInsets {
    if ([self isKindOfClass:[UIWindow class]] &&
        [NSStringFromClass(self.class) isEqualToString:@"WinitUIWindow"] &&
        self.rootViewController.presentedViewController == nil) {
        return UIEdgeInsetsZero;
    }
    return [self ergonote_safeAreaInsets];
}

@end

@interface ErgoNoteSceneDelegate : UIResponder <UIWindowSceneDelegate>
@property (strong, nonatomic) UIWindow *window;
@end

@implementation ErgoNoteSceneDelegate

- (void)scene:(UIScene *)scene
    willConnectToSession:(UISceneSession *)session
                 options:(UISceneConnectionOptions *)connectionOptions {
    (void)session;
    (void)connectionOptions;
    if ([scene isKindOfClass:[UIWindowScene class]]) {
        UIWindowScene *windowScene = (UIWindowScene *)scene;
        gActiveScene = windowScene;
        attachAllWindowsToActiveScene();
        if (self.window == nil && windowScene.windows.firstObject != nil) {
            self.window = windowScene.windows.firstObject;
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            attachAllWindowsToActiveScene();
            if (self.window == nil && windowScene.windows.firstObject != nil) {
                self.window = windowScene.windows.firstObject;
            }
        });
    }
}

- (void)sceneDidDisconnect:(UIScene *)scene {
    if (scene == gActiveScene) {
        gActiveScene = nil;
    }
}

@end

int main(void) {
    @autoreleasepool {
        ergonote_ios_main();
    }
    return 0;
}
