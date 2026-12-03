#import <UIKit/UIKit.h>

#ifdef IPOD_LINK_CLIENT
extern UIViewController *CreateLinkViewController(void);
#endif

#ifdef IPOD_QR_PROBE
#import <CoreImage/CoreImage.h>
#import <QuartzCore/QuartzCore.h>
#include <stdlib.h>
#include "qrengine.h"

static void LoadProbeQR(UILabel *status, UIImageView *imageView) {
    status.text = @"Solicitando QR…";
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        char *rawQR = NULL;
        char *rawError = RequestProbeQR(&rawQR);
        NSString *error = rawError ? [NSString stringWithUTF8String:rawError] : nil;
        NSData *message = rawQR ? [[NSString stringWithUTF8String:rawQR]
                                  dataUsingEncoding:NSUTF8StringEncoding] : nil;
        free(rawError);
        free(rawQR);

        UIImage *result = nil;
        if (message) {
            CIFilter *filter = [CIFilter filterWithName:@"CIQRCodeGenerator"];
            [filter setValue:message forKey:@"inputMessage"];
            CIImage *code = filter.outputImage;
            if (code) {
                CIImage *scaled = [code imageByApplyingTransform:CGAffineTransformMakeScale(6, 6)];
                CGImageRef rendered = [[CIContext contextWithOptions:nil]
                                       createCGImage:scaled fromRect:scaled.extent];
                if (rendered) {
                    result = [UIImage imageWithCGImage:rendered];
                    CGImageRelease(rendered);
                }
            }
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            imageView.image = result;
            imageView.hidden = result == nil;
            if (result) {
                status.text = @"QR recebido\nSessão de teste encerrada";
            } else {
                status.text = error ? [@"Falha no teste\n" stringByAppendingString:error]
                                    : @"Não foi possível renderizar o QR";
            }
        });
    });
}
#endif

@interface ProbeAppDelegate : UIResponder <UIApplicationDelegate>
@property (nonatomic, strong) UIWindow *window;
@end

@implementation ProbeAppDelegate

- (BOOL)application:(UIApplication *)application
    didFinishLaunchingWithOptions:(NSDictionary *)launchOptions {
#ifdef IPOD_LINK_CLIENT
    UIViewController *controller = CreateLinkViewController();
#else
    UIViewController *controller = [[UIViewController alloc] init];
    controller.view.backgroundColor = [UIColor whiteColor];

    UILabel *status = [[UILabel alloc] init];
    status.translatesAutoresizingMaskIntoConstraints = NO;
    status.numberOfLines = 0;
    status.textAlignment = NSTextAlignmentCenter;
    status.font = [UIFont preferredFontForTextStyle:UIFontTextStyleTitle2];
    status.text = [NSString stringWithFormat:@"App iniciado\niOS %@",
                   [UIDevice currentDevice].systemVersion];
    UILayoutGuide *safeArea = controller.view.safeAreaLayoutGuide;
#ifdef IPOD_QR_PROBE
    UIImageView *qr = [[UIImageView alloc] init];
    qr.contentMode = UIViewContentModeScaleAspectFit;
    qr.layer.magnificationFilter = kCAFilterNearest;
    qr.layer.minificationFilter = kCAFilterNearest;
    qr.hidden = YES;
    [qr.widthAnchor constraintEqualToConstant:250].active = YES;
    NSLayoutConstraint *square = [qr.heightAnchor constraintEqualToAnchor:qr.widthAnchor];
    square.priority = UILayoutPriorityRequired - 1;
    square.active = YES;

    UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:@[status, qr]];
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    stack.axis = UILayoutConstraintAxisVertical;
    stack.alignment = UIStackViewAlignmentCenter;
    stack.spacing = 16;
    [controller.view addSubview:stack];
    [NSLayoutConstraint activateConstraints:@[
        [stack.leadingAnchor constraintEqualToAnchor:safeArea.leadingAnchor constant:12],
        [stack.trailingAnchor constraintEqualToAnchor:safeArea.trailingAnchor constant:-12],
        [stack.centerYAnchor constraintEqualToAnchor:safeArea.centerYAnchor],
        [status.widthAnchor constraintLessThanOrEqualToAnchor:stack.widthAnchor]
    ]];
    LoadProbeQR(status, qr);
#else
    [controller.view addSubview:status];
    [NSLayoutConstraint activateConstraints:@[
        [status.leadingAnchor constraintEqualToAnchor:safeArea.leadingAnchor constant:20],
        [status.trailingAnchor constraintEqualToAnchor:safeArea.trailingAnchor constant:-20],
        [status.centerYAnchor constraintEqualToAnchor:safeArea.centerYAnchor]
    ]];
#endif
#endif

    self.window = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    self.window.rootViewController = controller;
    [self.window makeKeyAndVisible];
    NSLog(@"IPOD_PROBE_READY iOS %@", [UIDevice currentDevice].systemVersion);
    return YES;
}

@end

int main(int argc, char *argv[]) {
    @autoreleasepool {
        return UIApplicationMain(argc, argv, nil, NSStringFromClass([ProbeAppDelegate class]));
    }
}
