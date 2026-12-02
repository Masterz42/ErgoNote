#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <PhotosUI/PhotosUI.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <Vision/Vision.h>
#import <VisionKit/VisionKit.h>

#import <objc/runtime.h>

extern UIWindow *ergonote_ios_active_window(void);
extern UIViewController *ergonote_ios_top_view_controller(void);
extern UIEdgeInsets ergonote_ios_real_safe_area_insets(UIWindow *window);

extern void ergonote_ios_on_file_picked(const char *path_or_null);
extern void ergonote_ios_on_file_saved(bool ok, const char *name);
extern void ergonote_ios_on_tts_done(void);
extern void ergonote_ios_on_hardware_key(uint16_t key_code, uint8_t modifiers, bool pressed);
extern void ergonote_ios_request_repaint(void);

static CGFloat gKeyboardHeight = 0.0;
static BOOL gBridgeInitialized = NO;

static void ergonote_request_root_layout(void) {
    UIWindow *win = ergonote_ios_active_window();
    if (win != nil) {
        [win setNeedsLayout];
        if (win.rootViewController.view != nil) {
            [win.rootViewController.view setNeedsLayout];
        }
    }
}

static uint8_t ergonote_encode_modifiers(UIKeyModifierFlags flags) {
    uint8_t mods = 0;
    if ((flags & UIKeyModifierShift) != 0) mods |= 1u << 0;
    if ((flags & UIKeyModifierControl) != 0) mods |= 1u << 1;
    if ((flags & UIKeyModifierAlternate) != 0) mods |= 1u << 2;
    if ((flags & UIKeyModifierCommand) != 0) mods |= 1u << 3;
    return mods;
}

static uint16_t ergonote_map_key_command(UIKeyCommand *command) {
    if (command == nil || command.input == nil) {
        return 0;
    }
    NSString *input = command.input;
    if ([input isEqualToString:UIKeyInputLeftArrow]) return 1;
    if ([input isEqualToString:UIKeyInputRightArrow]) return 2;
    if ([input isEqualToString:UIKeyInputUpArrow]) return 3;
    if ([input isEqualToString:UIKeyInputDownArrow]) return 4;
    if ([input isEqualToString:UIKeyInputEscape]) return 5;
    if ([input isEqualToString:@"\t"]) return 6;
    if ([input isEqualToString:UIKeyInputHome]) return 8;
    if ([input isEqualToString:UIKeyInputEnd]) return 9;
    if ([input isEqualToString:UIKeyInputPageUp]) return 10;
    if ([input isEqualToString:UIKeyInputPageDown]) return 11;
    if ([input isEqualToString:@"\r"]) return 12;
    if ((command.modifierFlags & (UIKeyModifierCommand | UIKeyModifierControl)) != 0) {
        NSString *lower = input.lowercaseString;
        if ([lower isEqualToString:@"a"]) return 101;
        if ([lower isEqualToString:@"c"]) return 102;
        if ([lower isEqualToString:@"v"]) return 103;
        if ([lower isEqualToString:@"x"]) return 104;
        if ([lower isEqualToString:@"z"]) return 105;
        if ([lower isEqualToString:@"y"]) return 106;
        if ([lower isEqualToString:@"s"]) return 107;
        if ([lower isEqualToString:@"f"]) return 108;
    }
    return 0;
}

static void ergonote_swizzle_vc_method(Class cls, SEL origSel, SEL swizSel) {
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

static void ergonote_add_key_cmd(NSMutableArray<UIKeyCommand *> *list, NSString *input, UIKeyModifierFlags flags) {
    UIKeyCommand *cmd = [UIKeyCommand keyCommandWithInput:input
                                           modifierFlags:flags
                                                  action:@selector(ergonote_handleKeyCommand:)];
    cmd.wantsPriorityOverSystemBehavior = YES;
    [list addObject:cmd];
}

@implementation UIViewController (ErgoNoteHardwareKeys)

+ (void)load {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        ergonote_swizzle_vc_method(self, @selector(keyCommands), @selector(ergonote_keyCommands));
    });
}

- (NSArray<UIKeyCommand *> *)ergonote_keyCommands {
    if (![NSStringFromClass(self.class) isEqualToString:@"WinitUIViewController"] ||
        self.presentedViewController != nil) {
        return [self ergonote_keyCommands];
    }
    static NSArray<UIKeyCommand *> *gKeyCommands = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSMutableArray<UIKeyCommand *> *list = [NSMutableArray array];
        ergonote_add_key_cmd(list, UIKeyInputLeftArrow, 0);
        ergonote_add_key_cmd(list, UIKeyInputLeftArrow, UIKeyModifierShift);
        ergonote_add_key_cmd(list, UIKeyInputRightArrow, 0);
        ergonote_add_key_cmd(list, UIKeyInputRightArrow, UIKeyModifierShift);
        ergonote_add_key_cmd(list, UIKeyInputUpArrow, 0);
        ergonote_add_key_cmd(list, UIKeyInputUpArrow, UIKeyModifierShift);
        ergonote_add_key_cmd(list, UIKeyInputDownArrow, 0);
        ergonote_add_key_cmd(list, UIKeyInputDownArrow, UIKeyModifierShift);
        ergonote_add_key_cmd(list, UIKeyInputEscape, 0);
        ergonote_add_key_cmd(list, @"\t", 0);
        ergonote_add_key_cmd(list, @"\t", UIKeyModifierShift);
        ergonote_add_key_cmd(list, UIKeyInputHome, 0);
        ergonote_add_key_cmd(list, UIKeyInputEnd, 0);
        ergonote_add_key_cmd(list, UIKeyInputPageUp, 0);
        ergonote_add_key_cmd(list, UIKeyInputPageDown, 0);
        ergonote_add_key_cmd(list, @"\r", 0);
        ergonote_add_key_cmd(list, @"\r", UIKeyModifierShift);
        ergonote_add_key_cmd(list, @"a", UIKeyModifierCommand);
        ergonote_add_key_cmd(list, @"c", UIKeyModifierCommand);
        ergonote_add_key_cmd(list, @"v", UIKeyModifierCommand);
        ergonote_add_key_cmd(list, @"x", UIKeyModifierCommand);
        ergonote_add_key_cmd(list, @"z", UIKeyModifierCommand);
        ergonote_add_key_cmd(list, @"z", UIKeyModifierCommand | UIKeyModifierShift);
        ergonote_add_key_cmd(list, @"y", UIKeyModifierCommand);
        ergonote_add_key_cmd(list, @"s", UIKeyModifierCommand);
        ergonote_add_key_cmd(list, @"f", UIKeyModifierCommand);
        gKeyCommands = [list copy];
    });
    return gKeyCommands;
}

- (void)ergonote_handleKeyCommand:(UIKeyCommand *)command {
    uint16_t code = ergonote_map_key_command(command);
    if (code != 0) {
        uint8_t mods = ergonote_encode_modifiers(command.modifierFlags);
        ergonote_ios_on_hardware_key(code, mods, true);
        ergonote_ios_on_hardware_key(code, mods, false);
    }
}

@end

typedef void (*ErgoNoteInsertTextFn)(id, SEL, NSString *);
static ErgoNoteInsertTextFn gOrigWinitInsertText = NULL;

static void ergonote_winit_insert_text(id self, SEL _cmd, NSString *text) {
    if (text != nil && ([text isEqualToString:@"\n"] || [text isEqualToString:@"\r"] || [text isEqualToString:@"\r\n"])) {
        ergonote_ios_on_hardware_key(12, 0, true);
        ergonote_ios_on_hardware_key(12, 0, false);
        return;
    }
    if (text != nil && [text isEqualToString:@"\t"]) {
        ergonote_ios_on_hardware_key(6, 0, true);
        ergonote_ios_on_hardware_key(6, 0, false);
        return;
    }
    if (gOrigWinitInsertText != NULL) {
        gOrigWinitInsertText(self, _cmd, text);
    }
}

void ergonote_ios_hook_winit_view(UIView *view) {
    if (view == nil || ![NSStringFromClass(view.class) isEqualToString:@"WinitUIView"]) {
        return;
    }
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        Method m = class_getInstanceMethod(view.class, @selector(insertText:));
        if (m != NULL) {
            gOrigWinitInsertText = (ErgoNoteInsertTextFn)method_setImplementation(m, (IMP)ergonote_winit_insert_text);
        }
    });
}

static void ergonote_present_vc(UIViewController *vc) {
    if (vc == nil) {
        return;
    }
    UIViewController *presenter = ergonote_ios_top_view_controller();
    if (presenter == nil) {
        return;
    }
    if (vc.popoverPresentationController != nil) {
        UIView *host = presenter.view;
        vc.popoverPresentationController.sourceView = host;
        vc.popoverPresentationController.sourceRect = CGRectMake(CGRectGetMidX(host.bounds), CGRectGetMidY(host.bounds), 1.0, 1.0);
        vc.popoverPresentationController.permittedArrowDirections = 0;
    }
    [presenter presentViewController:vc animated:YES completion:nil];
}

static NSString *ergonote_tmp_dir(NSString *subdir) {
    NSString *caches = NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES).firstObject ?: NSTemporaryDirectory();
    NSString *dir = [[caches stringByAppendingPathComponent:@"ErgoNote"] stringByAppendingPathComponent:subdir];
    [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    return dir;
}

static NSString *ergonote_unique_file(NSString *subdir, NSString *ext) {
    NSString *dir = ergonote_tmp_dir(subdir);
    NSString *name = [NSString stringWithFormat:@"ergonote-%@.%@", NSUUID.UUID.UUIDString, ext ?: @"bin"];
    return [dir stringByAppendingPathComponent:name];
}

@interface ErgoNoteBridgeCoordinator : NSObject <
    VNDocumentCameraViewControllerDelegate,
    UIImagePickerControllerDelegate,
    UINavigationControllerDelegate,
    PHPickerViewControllerDelegate,
    UIDocumentPickerDelegate,
    AVSpeechSynthesizerDelegate
>
@property (nonatomic, strong) AVSpeechSynthesizer *synthesizer;
@property (nonatomic, strong) AVSpeechUtterance *activeUtterance;
@end

static ErgoNoteBridgeCoordinator *gCoordinator = nil;

@implementation ErgoNoteBridgeCoordinator

+ (instancetype)shared {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        gCoordinator = [[ErgoNoteBridgeCoordinator alloc] init];
        gCoordinator.synthesizer = [[AVSpeechSynthesizer alloc] init];
        gCoordinator.synthesizer.delegate = gCoordinator;
    });
    return gCoordinator;
}

#pragma mark - Keyboard notifications

- (void)keyboardWillShow:(NSNotification *)note {
    NSDictionary *info = note.userInfo;
    CGRect endFrame = [info[UIKeyboardFrameEndUserInfoKey] CGRectValue];
    UIWindow *win = ergonote_ios_active_window();
    if (win != nil) {
        CGRect converted = [win convertRect:endFrame fromView:nil];
        CGRect overlap = CGRectIntersection(win.bounds, converted);
        gKeyboardHeight = CGRectIsNull(overlap) ? 0.0 : overlap.size.height;
    } else {
        gKeyboardHeight = endFrame.size.height;
    }
    ergonote_ios_request_repaint();
}

- (void)keyboardWillHide:(NSNotification *)note {
    (void)note;
    gKeyboardHeight = 0.0;
    ergonote_ios_request_repaint();
}

#pragma mark - VNDocumentCameraViewControllerDelegate

- (void)documentCameraViewController:(VNDocumentCameraViewController *)controller
                 didFinishWithScan:(VNDocumentCameraScan *)scan {
    NSString *savedPath = nil;
    if (scan.pageCount > 0) {
        UIImage *img = [scan imageOfPageAtIndex:0];
        NSData *jpg = UIImageJPEGRepresentation(img, 0.92);
        if (jpg != nil) {
            NSString *dest = ergonote_unique_file(@"picked_tmp", @"jpg");
            if ([jpg writeToFile:dest atomically:YES]) {
                savedPath = dest;
            }
        }
    }
    [controller dismissViewControllerAnimated:YES completion:^{
        ergonote_request_root_layout();
        ergonote_ios_on_file_picked(savedPath ? savedPath.UTF8String : NULL);
    }];
}

- (void)documentCameraViewControllerDidCancel:(VNDocumentCameraViewController *)controller {
    [controller dismissViewControllerAnimated:YES completion:^{
        ergonote_request_root_layout();
        ergonote_ios_on_file_picked(NULL);
    }];
}

- (void)documentCameraViewController:(VNDocumentCameraViewController *)controller didFailWithError:(NSError *)error {
    (void)error;
    [controller dismissViewControllerAnimated:YES completion:^{
        ergonote_request_root_layout();
        ergonote_ios_on_file_picked(NULL);
    }];
}

#pragma mark - UIImagePickerControllerDelegate

- (void)imagePickerController:(UIImagePickerController *)picker didFinishPickingMediaWithInfo:(NSDictionary<UIImagePickerControllerInfoKey, id> *)info {
    UIImage *img = info[UIImagePickerControllerOriginalImage];
    NSString *savedPath = nil;
    if (img != nil) {
        NSData *jpg = UIImageJPEGRepresentation(img, 0.92);
        if (jpg != nil) {
            NSString *dest = ergonote_unique_file(@"picked_tmp", @"jpg");
            if ([jpg writeToFile:dest atomically:YES]) {
                savedPath = dest;
            }
        }
    }
    [picker dismissViewControllerAnimated:YES completion:^{
        ergonote_request_root_layout();
        ergonote_ios_on_file_picked(savedPath ? savedPath.UTF8String : NULL);
    }];
}

- (void)imagePickerControllerDidCancel:(UIImagePickerController *)picker {
    [picker dismissViewControllerAnimated:YES completion:^{
        ergonote_request_root_layout();
        ergonote_ios_on_file_picked(NULL);
    }];
}

#pragma mark - PHPickerViewControllerDelegate

- (void)picker:(PHPickerViewController *)picker didFinishPicking:(NSArray<PHPickerResult *> *)results {
    if (results.count == 0) {
        [picker dismissViewControllerAnimated:YES completion:^{
            ergonote_request_root_layout();
            ergonote_ios_on_file_picked(NULL);
        }];
        return;
    }
    NSItemProvider *provider = results.firstObject.itemProvider;
    [provider loadDataRepresentationForTypeIdentifier:UTTypeImage.identifier completionHandler:^(NSData * _Nullable data, NSError * _Nullable error) {
        (void)error;
        NSString *savedPath = nil;
        if (data != nil) {
            UIImage *decoded = [UIImage imageWithData:data];
            NSData *png = decoded != nil ? UIImagePNGRepresentation(decoded) : data;
            NSString *ext = decoded != nil ? @"png" : @"img";
            NSString *dest = ergonote_unique_file(@"picked_tmp", ext);
            if ([(png ?: data) writeToFile:dest atomically:YES]) {
                savedPath = dest;
            }
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            [picker dismissViewControllerAnimated:YES completion:^{
                ergonote_request_root_layout();
                ergonote_ios_on_file_picked(savedPath ? savedPath.UTF8String : NULL);
            }];
        });
    }];
}

#pragma mark - UIDocumentPickerDelegate

- (void)documentPicker:(UIDocumentPickerViewController *)controller didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    (void)controller;
    NSURL *url = urls.firstObject;
    if (url == nil) {
        ergonote_request_root_layout();
        ergonote_ios_on_file_picked(NULL);
        return;
    }
    BOOL accessed = [url startAccessingSecurityScopedResource];
    NSString *ext = url.pathExtension.length > 0 ? url.pathExtension : @"dat";
    NSString *origName = url.lastPathComponent;
    NSString *dir = ergonote_tmp_dir(@"picked_tmp");
    NSString *leaf = origName.length > 0 ? origName : [NSString stringWithFormat:@"document.%@", ext];
    NSString *dest = [dir stringByAppendingPathComponent:[NSString stringWithFormat:@"%@_%@", NSUUID.UUID.UUIDString, leaf]];
    NSError *copyErr = nil;
    BOOL ok = [[NSFileManager defaultManager] copyItemAtURL:url toURL:[NSURL fileURLWithPath:dest] error:&copyErr];
    if (accessed) {
        [url stopAccessingSecurityScopedResource];
    }
    ergonote_request_root_layout();
    ergonote_ios_on_file_picked(ok ? dest.UTF8String : NULL);
}

- (void)documentPickerWasCancelled:(UIDocumentPickerViewController *)controller {
    (void)controller;
    ergonote_request_root_layout();
    ergonote_ios_on_file_picked(NULL);
}

#pragma mark - AVSpeechSynthesizerDelegate

- (void)speechSynthesizer:(AVSpeechSynthesizer *)synthesizer didFinishSpeechUtterance:(AVSpeechUtterance *)utterance {
    (void)synthesizer;
    if (utterance == self.activeUtterance) {
        self.activeUtterance = nil;
        ergonote_ios_on_tts_done();
        ergonote_ios_request_repaint();
    }
}

- (void)speechSynthesizer:(AVSpeechSynthesizer *)synthesizer didCancelSpeechUtterance:(AVSpeechUtterance *)utterance {
    (void)synthesizer;
    if (utterance == self.activeUtterance) {
        self.activeUtterance = nil;
    }
}

@end

#pragma mark - C Bridge Entrypoints called by Rust

void ergonote_ios_init_bridge(void) {
    if (gBridgeInitialized) {
        return;
    }
    gBridgeInitialized = YES;
    dispatch_async(dispatch_get_main_queue(), ^{
        ErgoNoteBridgeCoordinator *coord = [ErgoNoteBridgeCoordinator shared];
        NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
        [nc addObserver:coord selector:@selector(keyboardWillShow:) name:UIKeyboardWillShowNotification object:nil];
        [nc addObserver:coord selector:@selector(keyboardWillHide:) name:UIKeyboardWillHideNotification object:nil];
    });
}

void ergonote_ios_get_insets(float *left, float *top, float *right, float *bottom) {
    __block float l = 0.0f, t = 0.0f, r = 0.0f, b = 0.0f;
    void (^readBlock)(void) = ^{
        UIWindow *win = ergonote_ios_active_window();
        if (win != nil) {
            UIEdgeInsets insets = ergonote_ios_real_safe_area_insets(win);
            l = (float)insets.left;
            t = (float)insets.top;
            r = (float)insets.right;
            b = (float)MAX(insets.bottom, gKeyboardHeight);
        } else {
            b = (float)gKeyboardHeight;
        }
    };
    if ([NSThread isMainThread]) {
        readBlock();
    } else {
        dispatch_sync(dispatch_get_main_queue(), readBlock);
    }
    if (left) *left = l;
    if (top) *top = t;
    if (right) *right = r;
    if (bottom) *bottom = b;
}

void ergonote_ios_open_url(const char *url_cstr) {
    if (url_cstr == NULL) {
        return;
    }
    NSString *str = [NSString stringWithUTF8String:url_cstr];
    if (str.length == 0) {
        return;
    }
    NSURL *url = [NSURL URLWithString:str];
    if (url == nil) {
        return;
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        [UIApplication.sharedApplication openURL:url options:@{} completionHandler:nil];
    });
}

void ergonote_ios_pick_file(const char *mime_cstr) {
    NSString *mime = mime_cstr ? [NSString stringWithUTF8String:mime_cstr] : @"*/*";
    dispatch_async(dispatch_get_main_queue(), ^{
        ErgoNoteBridgeCoordinator *coord = [ErgoNoteBridgeCoordinator shared];
        if ([mime isEqualToString:@"camera/photo"]) {
            if ([VNDocumentCameraViewController isSupported]) {
                VNDocumentCameraViewController *scanner = [[VNDocumentCameraViewController alloc] init];
                scanner.delegate = coord;
                ergonote_present_vc(scanner);
                return;
            }
            UIImagePickerController *picker = [[UIImagePickerController alloc] init];
            picker.delegate = coord;
            if ([UIImagePickerController isSourceTypeAvailable:UIImagePickerControllerSourceTypeCamera]) {
                picker.sourceType = UIImagePickerControllerSourceTypeCamera;
            } else {
                picker.sourceType = UIImagePickerControllerSourceTypePhotoLibrary;
            }
            ergonote_present_vc(picker);
            return;
        }
        if ([mime isEqualToString:@"image/*"]) {
            PHPickerConfiguration *config = [[PHPickerConfiguration alloc] init];
            config.selectionLimit = 1;
            config.filter = [PHPickerFilter imagesFilter];
            PHPickerViewController *picker = [[PHPickerViewController alloc] initWithConfiguration:config];
            picker.delegate = coord;
            ergonote_present_vc(picker);
            return;
        }
        NSArray<UTType *> *types = nil;
        if ([mime isEqualToString:@"application/pdf"]) {
            types = @[UTTypePDF];
        } else if ([mime isEqualToString:@"application/zip"]) {
            types = @[UTTypeZIP];
        } else {
            types = @[UTTypeItem];
        }
        UIDocumentPickerViewController *docPicker = [[UIDocumentPickerViewController alloc] initForOpeningContentTypes:types asCopy:YES];
        docPicker.delegate = coord;
        docPicker.allowsMultipleSelection = NO;
        ergonote_present_vc(docPicker);
    });
}

void ergonote_ios_print_html(const char *title_cstr, const char *path_cstr) {
    if (path_cstr == NULL) {
        return;
    }
    NSString *path = [NSString stringWithUTF8String:path_cstr];
    NSString *title = title_cstr ? [NSString stringWithUTF8String:title_cstr] : @"ErgoNote";
    NSString *html = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil];
    if (html == nil) {
        return;
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        UIPrintInteractionController *controller = [UIPrintInteractionController sharedPrintController];
        UIPrintInfo *info = [UIPrintInfo printInfo];
        info.outputType = UIPrintInfoOutputGeneral;
        info.jobName = title.length > 0 ? title : @"ErgoNote";
        controller.printInfo = info;
        UIMarkupTextPrintFormatter *formatter = [[UIMarkupTextPrintFormatter alloc] initWithMarkupText:html];
        controller.printFormatter = formatter;
        UIViewController *presenter = ergonote_ios_top_view_controller();
        if (UIDevice.currentDevice.userInterfaceIdiom == UIUserInterfaceIdiomPad && presenter != nil) {
            UIView *view = presenter.view;
            CGRect rect = CGRectMake(CGRectGetMidX(view.bounds), CGRectGetMidY(view.bounds), 1.0, 1.0);
            [controller presentFromRect:rect inView:view animated:YES completionHandler:^(UIPrintInteractionController * _Nonnull ctrl, BOOL completed, NSError * _Nullable err) {
                (void)ctrl;
                (void)err;
                ergonote_ios_on_file_saved(completed, title.UTF8String);
            }];
        } else {
            [controller presentAnimated:YES completionHandler:^(UIPrintInteractionController * _Nonnull ctrl, BOOL completed, NSError * _Nullable err) {
                (void)ctrl;
                (void)err;
                ergonote_ios_on_file_saved(completed, title.UTF8String);
            }];
        }
    });
}

void ergonote_ios_share_or_save_file(const char *path_cstr, const char *name_cstr) {
    if (path_cstr == NULL) {
        return;
    }
    NSString *path = [NSString stringWithUTF8String:path_cstr];
    NSString *name = name_cstr ? [NSString stringWithUTF8String:name_cstr] : path.lastPathComponent;
    NSURL *fileURL = [NSURL fileURLWithPath:path];
    dispatch_async(dispatch_get_main_queue(), ^{
        UIActivityViewController *activity = [[UIActivityViewController alloc] initWithActivityItems:@[fileURL] applicationActivities:nil];
        activity.completionWithItemsHandler = ^(UIActivityType _Nullable activityType, BOOL completed, NSArray * _Nullable returnedItems, NSError * _Nullable activityError) {
            (void)activityType;
            (void)returnedItems;
            (void)activityError;
            ergonote_ios_on_file_saved(completed, name.UTF8String);
        };
        ergonote_present_vc(activity);
    });
}

void ergonote_ios_tts_speak(const char *text_cstr, const char *locale_cstr, float rate) {
    if (text_cstr == NULL) {
        return;
    }
    NSString *text = [NSString stringWithUTF8String:text_cstr];
    if (text.length == 0) {
        return;
    }
    NSString *locale = locale_cstr ? [NSString stringWithUTF8String:locale_cstr] : @"fr-FR";
    dispatch_async(dispatch_get_main_queue(), ^{
        ErgoNoteBridgeCoordinator *coord = [ErgoNoteBridgeCoordinator shared];
        if (coord.synthesizer.isSpeaking) {
            [coord.synthesizer stopSpeakingAtBoundary:AVSpeechBoundaryImmediate];
        }
        AVSpeechUtterance *utterance = [[AVSpeechUtterance alloc] initWithString:text];
        AVSpeechSynthesisVoice *voice = [AVSpeechSynthesisVoice voiceWithLanguage:locale];
        if (voice != nil) {
            utterance.voice = voice;
        }
        float mapped = AVSpeechUtteranceDefaultSpeechRate * (rate > 0.1f ? rate : 1.0f);
        if (mapped < AVSpeechUtteranceMinimumSpeechRate) mapped = AVSpeechUtteranceMinimumSpeechRate;
        if (mapped > AVSpeechUtteranceMaximumSpeechRate) mapped = AVSpeechUtteranceMaximumSpeechRate;
        utterance.rate = mapped;
        coord.activeUtterance = utterance;
        [coord.synthesizer speakUtterance:utterance];
    });
}

void ergonote_ios_tts_stop(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        ErgoNoteBridgeCoordinator *coord = [ErgoNoteBridgeCoordinator shared];
        coord.activeUtterance = nil;
        if (coord.synthesizer.isSpeaking) {
            [coord.synthesizer stopSpeakingAtBoundary:AVSpeechBoundaryImmediate];
        }
    });
}

char *ergonote_ios_ocr_image(const uint8_t *bytes, size_t len) {
    if (bytes == NULL || len == 0) {
        return NULL;
    }
    @autoreleasepool {
        NSData *data = [NSData dataWithBytes:bytes length:len];
        UIImage *image = [UIImage imageWithData:data];
        CGImageRef cgImg = image.CGImage;
        if (cgImg == NULL) {
            return NULL;
        }
        size_t imgW = CGImageGetWidth(cgImg);
        size_t imgH = CGImageGetHeight(cgImg);
        if (imgW < 4 || imgH < 4) {
            return NULL;
        }
        __block NSMutableArray<NSString *> *rows = [NSMutableArray array];
        [rows addObject:[NSString stringWithFormat:@"%zu\t%zu", imgW, imgH]];
        VNRecognizeTextRequest *req = [[VNRecognizeTextRequest alloc] initWithCompletionHandler:^(VNRequest * _Nonnull request, NSError * _Nullable error) {
            if (error != nil) {
                return;
            }
            for (VNRecognizedTextObservation *obs in request.results) {
                VNRecognizedText *top = [obs topCandidates:1].firstObject;
                NSString *clean = [[top.string stringByReplacingOccurrencesOfString:@"\t" withString:@" "]
                    stringByReplacingOccurrencesOfString:@"\n" withString:@" "];
                clean = [clean stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
                if (clean.length == 0) {
                    continue;
                }
                CGRect b = obs.boundingBox;
                double x0 = b.origin.x * (double)imgW;
                double x1 = (b.origin.x + b.size.width) * (double)imgW;
                double y0 = (1.0 - (b.origin.y + b.size.height)) * (double)imgH;
                double y1 = (1.0 - b.origin.y) * (double)imgH;
                [rows addObject:[NSString stringWithFormat:@"%.2f\t%.2f\t%.2f\t%.2f\t%@", x0, y0, x1, y1, clean]];
            }
        }];
        req.recognitionLevel = VNRequestTextRecognitionLevelAccurate;
        req.usesLanguageCorrection = YES;
        req.recognitionLanguages = @[@"fr-FR", @"en-US"];
        VNImageRequestHandler *handler = [[VNImageRequestHandler alloc] initWithCGImage:cgImg options:@{}];
        NSError *err = nil;
        if (![handler performRequests:@[req] error:&err] || err != nil) {
            return NULL;
        }
        if (rows.count <= 1) {
            return NULL;
        }
        NSString *joined = [rows componentsJoinedByString:@"\n"];
        const char *utf8 = joined.UTF8String;
        return utf8 ? strdup(utf8) : NULL;
    }
}

#pragma mark - Clipboard (`UIPasteboard`)

static char *ergonote_copy_utf8(NSString *s) {
    if (s == nil) {
        return NULL;
    }
    const char *utf8 = s.UTF8String;
    return utf8 ? strdup(utf8) : NULL;
}

char *ergonote_ios_clipboard_get_text(void) {
    __block char *out = NULL;
    void (^block)(void) = ^{
        out = ergonote_copy_utf8(UIPasteboard.generalPasteboard.string);
    };
    if ([NSThread isMainThread]) block(); else dispatch_sync(dispatch_get_main_queue(), block);
    return out;
}

char *ergonote_ios_clipboard_get_html(void) {
    __block char *out = NULL;
    void (^block)(void) = ^{
        UIPasteboard *pb = UIPasteboard.generalPasteboard;
        id val = [pb valueForPasteboardType:UTTypeHTML.identifier];
        if ([val isKindOfClass:[NSString class]]) {
            out = ergonote_copy_utf8((NSString *)val);
        } else if ([val isKindOfClass:[NSData class]]) {
            NSString *decoded = [[NSString alloc] initWithData:(NSData *)val encoding:NSUTF8StringEncoding];
            out = ergonote_copy_utf8(decoded);
        }
    };
    if ([NSThread isMainThread]) block(); else dispatch_sync(dispatch_get_main_queue(), block);
    return out;
}

bool ergonote_ios_clipboard_has_image(void) {
    __block BOOL has = NO;
    void (^block)(void) = ^{
        has = UIPasteboard.generalPasteboard.hasImages;
    };
    if ([NSThread isMainThread]) block(); else dispatch_sync(dispatch_get_main_queue(), block);
    return has ? true : false;
}

uint8_t *ergonote_ios_clipboard_get_png(size_t *out_len) {
    __block uint8_t *buf = NULL;
    __block size_t len = 0;
    void (^block)(void) = ^{
        UIImage *img = UIPasteboard.generalPasteboard.image;
        if (img != nil) {
            NSData *png = UIImagePNGRepresentation(img);
            if (png.length > 0) {
                len = (size_t)png.length;
                buf = (uint8_t *)malloc(len);
                if (buf != NULL) {
                    memcpy(buf, png.bytes, len);
                } else {
                    len = 0;
                }
            }
        }
    };
    if ([NSThread isMainThread]) block(); else dispatch_sync(dispatch_get_main_queue(), block);
    if (out_len) *out_len = len;
    return buf;
}

void ergonote_ios_clipboard_set_text(const char *text_cstr) {
    if (text_cstr == NULL) {
        return;
    }
    NSString *text = [NSString stringWithUTF8String:text_cstr] ?: @"";
    dispatch_async(dispatch_get_main_queue(), ^{
        UIPasteboard.generalPasteboard.string = text;
    });
}

void ergonote_ios_clipboard_set_html(const char *html_cstr, const char *text_cstr) {
    NSString *html = html_cstr ? [NSString stringWithUTF8String:html_cstr] : @"";
    NSString *text = text_cstr ? [NSString stringWithUTF8String:text_cstr] : @"";
    dispatch_async(dispatch_get_main_queue(), ^{
        NSMutableDictionary *item = [NSMutableDictionary dictionary];
        if (html.length > 0) {
            item[UTTypeHTML.identifier] = html;
        }
        if (text.length > 0) {
            item[UTTypeUTF8PlainText.identifier] = text;
        }
        if (item.count > 0) {
            UIPasteboard.generalPasteboard.items = @[item];
        }
    });
}

void ergonote_ios_free_mem(void *ptr) {
    free(ptr);
}
