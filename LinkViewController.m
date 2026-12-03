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
@property (nonatomic, strong) UIStackView *pairingPanel;
@property (nonatomic, strong) UIStackView *chatPanel;
@property (nonatomic, strong) UITextField *recipient;
@property (nonatomic, strong) UITextField *draft;
@property (nonatomic, strong) UITextView *transcript;
@property (nonatomic, strong) UILabel *sendStatus;
@property (nonatomic, strong) UIButton *sendButton;
@property (nonatomic) BOOL sending;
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
    self.pairingPanel = stack;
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
    [self prepareChatPanel];
    [self startSession];
}

- (void)prepareChatPanel {
    UILabel *heading = [[UILabel alloc] init];
    heading.text = @"Conectado ao WhatsApp";
    heading.font = [UIFont preferredFontForTextStyle:UIFontTextStyleHeadline];
    self.recipient = [[UITextField alloc] init];
    self.recipient.placeholder = @"Número com código do país";
    self.recipient.borderStyle = UITextBorderStyleRoundedRect;
    self.recipient.keyboardType = UIKeyboardTypePhonePad;
    self.recipient.accessibilityLabel = @"Número de destino";
    self.draft = [[UITextField alloc] init];
    self.draft.placeholder = @"Mensagem";
    self.draft.borderStyle = UITextBorderStyleRoundedRect;
    self.draft.accessibilityLabel = @"Mensagem de texto";

    self.sendButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [self.sendButton setTitle:@"Enviar" forState:UIControlStateNormal];
    [self.sendButton addTarget:self action:@selector(sendText) forControlEvents:UIControlEventTouchUpInside];
    self.sendStatus = [[UILabel alloc] init];
    self.sendStatus.numberOfLines = 0;
    self.sendStatus.font = [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];

    self.transcript = [[UITextView alloc] init];
    self.transcript.editable = NO;
    self.transcript.font = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
    self.transcript.backgroundColor = [UIColor colorWithWhite:0.96 alpha:1];
    self.transcript.accessibilityLabel = @"Mensagens recentes";
    [self.transcript setContentHuggingPriority:UILayoutPriorityDefaultLow
                                     forAxis:UILayoutConstraintAxisVertical];

    self.chatPanel = [[UIStackView alloc] initWithArrangedSubviews:@[
        heading, self.recipient, self.draft, self.sendButton, self.sendStatus, self.transcript
    ]];
    self.chatPanel.translatesAutoresizingMaskIntoConstraints = NO;
    self.chatPanel.axis = UILayoutConstraintAxisVertical;
    self.chatPanel.spacing = 8;
    self.chatPanel.hidden = YES;
    [self.view addSubview:self.chatPanel];
    UILayoutGuide *safeArea = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [self.chatPanel.topAnchor constraintEqualToAnchor:safeArea.topAnchor constant:12],
        [self.chatPanel.bottomAnchor constraintEqualToAnchor:safeArea.bottomAnchor constant:-12],
        [self.chatPanel.leadingAnchor constraintEqualToAnchor:safeArea.leadingAnchor constant:14],
        [self.chatPanel.trailingAnchor constraintEqualToAnchor:safeArea.trailingAnchor constant:-14]
    ]];
}

- (void)sendText {
    if (self.sending) {
        return;
    }
    NSString *number = [self.recipient.text copy] ?: @"";
    NSString *text = [self.draft.text copy] ?: @"";
    self.sending = YES;
    self.sendButton.enabled = NO;
    self.sendStatus.text = @"Enviando…";
    [self.view endEditing:YES];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        char *raw = SendLinkText((char *)number.UTF8String, (char *)text.UTF8String);
        NSString *error = raw ? [NSString stringWithUTF8String:raw] : nil;
        free(raw);
        dispatch_async(dispatch_get_main_queue(), ^{
            self.sending = NO;
            self.sendButton.enabled = YES;
            if (!error && [self.draft.text isEqualToString:text]) {
                self.draft.text = @"";
            }
            self.sendStatus.text = error ?: @"Envio confirmado pelo WhatsApp.";
        });
    });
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

    BOOL connected = [state isEqualToString:@"connected"];
    if (!connected && !self.chatPanel.hidden) {
        [self.view endEditing:YES];
    }
    self.pairingPanel.hidden = connected;
    self.chatPanel.hidden = !connected;
    if (connected) {
        NSMutableArray<NSString *> *lines = [NSMutableArray array];
        for (NSDictionary *entry in result[@"messages"]) {
            NSString *direction = [entry[@"outgoing"] boolValue] ? @"Para" : @"De";
            [lines addObject:[NSString stringWithFormat:@"%@ %@\n%@", direction, entry[@"peer"], entry[@"text"]]];
        }
        NSString *recent = lines.count ? [lines componentsJoinedByString:@"\n\n"] : @"Nenhuma mensagem nesta sessão.";
        if (![self.transcript.text isEqualToString:recent]) {
            self.transcript.text = recent;
            [self.transcript scrollRangeToVisible:NSMakeRange(recent.length - 1, 1)];
        }
    }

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
