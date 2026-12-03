#import <UIKit/UIKit.h>
#import <CoreImage/CoreImage.h>
#import <QuartzCore/QuartzCore.h>
#include <stdlib.h>
#include <string.h>
#include "qrengine.h"

@interface LinkViewController : UIViewController
@property (nonatomic, strong) UILabel *status;
@property (nonatomic, strong) UIImageView *codeView;
@property (nonatomic, strong) UIButton *retry;
@property (nonatomic, strong) NSTimer *pollTimer;
@property (nonatomic, copy) NSString *shownCode;
@end

@implementation LinkViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor whiteColor];
    self.status = [[UILabel alloc] init];
    self.status.numberOfLines = 0;
    self.status.textAlignment = NSTextAlignmentCenter;
    self.status.font = [UIFont preferredFontForTextStyle:UIFontTextStyleHeadline];

    self.codeView = [[UIImageView alloc] init];
    self.codeView.contentMode = UIViewContentModeScaleAspectFit;
    self.codeView.layer.magnificationFilter = kCAFilterNearest;
    self.codeView.layer.minificationFilter = kCAFilterNearest;
    self.codeView.hidden = YES;
    [self.codeView.widthAnchor constraintEqualToConstant:246].active = YES;
    NSLayoutConstraint *square = [self.codeView.heightAnchor constraintEqualToAnchor:self.codeView.widthAnchor];
    square.priority = UILayoutPriorityRequired - 1;
    square.active = YES;

    self.retry = [UIButton buttonWithType:UIButtonTypeSystem];
    [self.retry setTitle:@"Tentar novamente" forState:UIControlStateNormal];
    [self.retry addTarget:self action:@selector(startSession) forControlEvents:UIControlEventTouchUpInside];
    UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:@[self.status, self.codeView, self.retry]];
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    stack.axis = UILayoutConstraintAxisVertical;
    stack.alignment = UIStackViewAlignmentCenter;
    stack.spacing = 16;
    [self.view addSubview:stack];
    UILayoutGuide *safeArea = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [stack.leadingAnchor constraintEqualToAnchor:safeArea.leadingAnchor constant:14],
        [stack.trailingAnchor constraintEqualToAnchor:safeArea.trailingAnchor constant:-14],
        [stack.centerYAnchor constraintEqualToAnchor:safeArea.centerYAnchor],
        [self.status.widthAnchor constraintLessThanOrEqualToAnchor:stack.widthAnchor]
    ]];
    [self startSession];
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    self.pollTimer = [NSTimer scheduledTimerWithTimeInterval:0.5 target:self
                              selector:@selector(refreshStatus:) userInfo:nil repeats:YES];
}

- (void)viewDidDisappear:(BOOL)animated {
    [super viewDidDisappear:animated];
    [self.pollTimer invalidate];
    self.pollTimer = nil;
}

- (void)startSession {
    NSFileManager *files = [NSFileManager defaultManager];
    NSURL *support = [[files URLsForDirectory:NSApplicationSupportDirectory
                                  inDomains:NSUserDomainMask] firstObject];
    NSURL *folder = [support URLByAppendingPathComponent:@"LinkedSession" isDirectory:YES];
    NSDictionary *attributes = @{NSFileProtectionKey: NSFileProtectionCompleteUntilFirstUserAuthentication,
                                 NSFilePosixPermissions: @0700};
    if (!folder || ![files createDirectoryAtURL:folder withIntermediateDirectories:YES
                                     attributes:attributes error:NULL] ||
        ![folder setResourceValue:@YES forKey:NSURLIsExcludedFromBackupKey error:NULL]) {
        self.status.text = @"Não foi possível preparar o armazenamento local.";
        self.retry.hidden = NO;
        return;
    }

    self.status.text = @"Conectando…";
    self.retry.hidden = YES;
    NSURL *database = [folder URLByAppendingPathComponent:@"session.sqlite"];
    StartLinkSession((char *)database.fileSystemRepresentation);
}

- (void)refreshStatus:(NSTimer *)timer {
    char *raw = ReadLinkStatus();
    if (!raw) {
        return;
    }
    NSData *data = [NSData dataWithBytes:raw length:strlen(raw)];
    free(raw);
    NSDictionary *result = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
    NSString *state = result[@"state"];
    if (state.length == 0) {
        return;
    }
    NSDictionary *messages = @{
        @"connecting": @"Conectando…",
        @"qr": @"No celular da conta de teste, abra Aparelhos conectados e escaneie o QR.",
        @"linking": @"Conta vinculada. Aguardando conexão…",
        @"connected": @"Dispositivo vinculado\nConectado ao WhatsApp",
        @"reconnecting": @"Reconectando…",
        @"logged_out": @"A sessão foi encerrada pelo WhatsApp.",
        @"outdated": @"O WhatsApp recusou a versão do cliente.",
        @"expired": @"O código ou a conexão expirou.",
        @"storage_error": @"Não foi possível abrir a sessão local.",
        @"connection_error": @"Falha na conexão com o WhatsApp.",
        @"pairing_error": @"Não foi possível vincular o aparelho."
    };
    self.status.text = messages[state] ?: @"Falha no teste de vinculação.";
    self.retry.hidden = [result[@"busy"] boolValue];

    NSString *code = result[@"qr"];
    if (code.length == 0) {
        self.shownCode = nil;
        self.codeView.hidden = YES;
        self.codeView.image = nil;
    } else if (![self.shownCode isEqualToString:code]) {
        CIFilter *filter = [CIFilter filterWithName:@"CIQRCodeGenerator"];
        [filter setValue:[code dataUsingEncoding:NSUTF8StringEncoding] forKey:@"inputMessage"];
        CIImage *image = filter.outputImage;
        if (image) {
            CIImage *scaled = [image imageByApplyingTransform:CGAffineTransformMakeScale(6, 6)];
            CGImageRef rendered = [[CIContext contextWithOptions:nil]
                                   createCGImage:scaled fromRect:scaled.extent];
            if (rendered) {
                self.shownCode = code;
                self.codeView.image = [UIImage imageWithCGImage:rendered];
                self.codeView.hidden = NO;
                CGImageRelease(rendered);
            }
        }
    }
}

@end

UIViewController *CreateLinkViewController(void) {
    return [[LinkViewController alloc] init];
}
