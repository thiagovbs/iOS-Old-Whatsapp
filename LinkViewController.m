#import <UIKit/UIKit.h>
#import <CoreImage/CoreImage.h>
#import <QuartzCore/QuartzCore.h>
#import <QuickLook/QuickLook.h>
#include <stdlib.h>
#include <string.h>
#include "qrengine.h"

static UIColor *Color(NSUInteger rgb) {
    return [UIColor colorWithRed:((rgb >> 16) & 255) / 255.0
                           green:((rgb >> 8) & 255) / 255.0
                            blue:(rgb & 255) / 255.0 alpha:1];
}

static id DecodeJSON(char *raw) {
    if (!raw) return nil;
    NSData *data = [NSData dataWithBytes:raw length:strlen(raw)];
    free(raw);
    return [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
}

static NSDictionary *Snapshot(NSString *path) {
    return DecodeJSON(ReadLinkStatus((char *)path.fileSystemRepresentation)) ?: @{};
}

static NSString *AccountPath(NSString *account) {
    NSFileManager *files = [NSFileManager defaultManager];
    NSURL *support = [[files URLsForDirectory:NSApplicationSupportDirectory inDomains:NSUserDomainMask] firstObject];
    NSURL *root = [support URLByAppendingPathComponent:@"LinkedSession" isDirectory:YES];
    NSURL *folder = [account isEqualToString:@"principal"] ? root : [root URLByAppendingPathComponent:account isDirectory:YES];
    NSDictionary *attributes = @{NSFileProtectionKey: NSFileProtectionCompleteUntilFirstUserAuthentication,
                                 NSFilePosixPermissions: @0700};
    if (!folder || ![files createDirectoryAtURL:folder withIntermediateDirectories:YES attributes:attributes error:NULL] ||
        ![root setResourceValue:@YES forKey:NSURLIsExcludedFromBackupKey error:NULL]) return nil;
    return [folder URLByAppendingPathComponent:@"session.sqlite"].path;
}

static NSString *ConnectionText(NSString *state) {
    return @{
        @"connecting": @"Conectando…", @"qr": @"Escaneie pelo menu Aparelhos conectados.",
        @"linking": @"Concluindo vinculação…", @"connected": @"Conectado",
        @"reconnecting": @"Reconectando…", @"logged_out": @"A sessão foi encerrada.",
        @"outdated": @"Versão recusada pelo WhatsApp.", @"expired": @"O código expirou.",
        @"storage_error": @"Não foi possível abrir a sessão local.",
        @"connection_error": @"Não foi possível conectar.",
        @"pairing_error": @"Não foi possível vincular a conta."
    }[state ?: @""] ?: @"Toque em Conectar para começar.";
}

static NSString *MessageTime(NSNumber *timestamp) {
    if (timestamp.doubleValue <= 0) return @"";
    static NSDateFormatter *formatter;
    if (!formatter) {
        formatter = [[NSDateFormatter alloc] init];
        formatter.timeStyle = NSDateFormatterShortStyle;
    }
    return [formatter stringFromDate:[NSDate dateWithTimeIntervalSince1970:timestamp.doubleValue]];
}

static UIImage *MenuIcon(NSUInteger index) {
    UIGraphicsBeginImageContextWithOptions(CGSizeMake(24, 24), NO, 0);
    UIBezierPath *path = [UIBezierPath bezierPath];
    path.lineWidth = 1.8;
    path.lineJoinStyle = kCGLineJoinRound;
    path.lineCapStyle = kCGLineCapRound;
    if (index == 0) {
        [path appendPath:[UIBezierPath bezierPathWithRoundedRect:CGRectMake(3, 4, 18, 13) cornerRadius:3]];
        [path moveToPoint:CGPointMake(7, 17)];
        [path addLineToPoint:CGPointMake(7, 21)];
        [path addLineToPoint:CGPointMake(12, 17)];
    } else if (index == 1) {
        [path appendPath:[UIBezierPath bezierPathWithOvalInRect:CGRectMake(3, 3, 18, 18)]];
        [path moveToPoint:CGPointMake(8, 12)];
        [path addLineToPoint:CGPointMake(16, 12)];
        [path moveToPoint:CGPointMake(12, 8)];
        [path addLineToPoint:CGPointMake(12, 16)];
    } else {
        [path appendPath:[UIBezierPath bezierPathWithOvalInRect:CGRectMake(8, 4, 8, 8)]];
        [path moveToPoint:CGPointMake(4, 21)];
        [path addQuadCurveToPoint:CGPointMake(20, 21) controlPoint:CGPointMake(12, 8)];
    }
    [[UIColor blackColor] setStroke];
    [path stroke];
    UIImage *image = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    return [image imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
}

@interface RetroSearchController : UITableViewController <UISearchBarDelegate>
@property (nonatomic, copy) NSString *accountPath;
@property (nonatomic, copy) NSString *chat;
@property (nonatomic, copy) void (^openMatch)(NSDictionary *);
@property (nonatomic, strong) UISearchBar *search;
@property (nonatomic, copy) NSArray<NSDictionary *> *matches;
@property (nonatomic) NSUInteger searchGeneration;
@end

@implementation RetroSearchController
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = self.chat.length ? @"Buscar na conversa" : @"Buscar mensagens";
    self.search = [[UISearchBar alloc] initWithFrame:CGRectMake(0, 0, 320, 49)];
    self.search.delegate = self;
    self.search.placeholder = @"Buscar mensagens";
    self.search.searchBarStyle = UISearchBarStyleMinimal;
    self.tableView.tableHeaderView = self.search;
    self.tableView.tableFooterView = [[UIView alloc] initWithFrame:CGRectZero];
    self.tableView.rowHeight = 64;
    self.tableView.keyboardDismissMode = UIScrollViewKeyboardDismissModeOnDrag;
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    [self.search becomeFirstResponder];
}

- (void)searchBarSearchButtonClicked:(UISearchBar *)searchBar { [searchBar resignFirstResponder]; }

- (void)searchBar:(UISearchBar *)searchBar textDidChange:(NSString *)text {
    NSUInteger generation = ++self.searchGeneration;
    NSString *query = [text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (!query.length) {
        self.matches = @[];
        self.tableView.backgroundView = nil;
        [self.tableView reloadData];
        return;
    }
    NSString *path = self.accountPath;
    NSString *chat = self.chat ?: @"";
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 220 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        if (generation != self.searchGeneration) return;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            NSArray *matches = DecodeJSON(SearchLinkMessages((char *)path.fileSystemRepresentation,
                (char *)chat.UTF8String, (char *)query.UTF8String));
            dispatch_async(dispatch_get_main_queue(), ^{
                if (generation != self.searchGeneration) return;
                self.matches = matches ?: @[];
                UILabel *empty = [[UILabel alloc] init];
                empty.text = matches ? @"Nenhuma mensagem encontrada." : @"Não foi possível carregar a busca.";
                empty.textAlignment = NSTextAlignmentCenter;
                empty.textColor = Color(0x52615E);
                self.tableView.backgroundView = self.matches.count ? nil : empty;
                [self.tableView reloadData];
            });
        });
    });
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return self.matches.count;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"match"];
    if (!cell) cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"match"];
    NSDictionary *item = self.matches[indexPath.row];
    NSDate *date = [NSDate dateWithTimeIntervalSince1970:[item[@"time"] doubleValue]];
    NSString *when = [NSDateFormatter localizedStringFromDate:date dateStyle:NSDateFormatterShortStyle timeStyle:NSDateFormatterShortStyle];
    cell.textLabel.text = [NSString stringWithFormat:@"%@ · %@", item[@"peer"], when];
    NSString *body = item[@"text"];
    NSMutableAttributedString *highlight = [[NSMutableAttributedString alloc] initWithString:body];
    for (NSString *word in [self.search.text componentsSeparatedByCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet]) {
        if (!word.length) continue;
        NSRange range = [body rangeOfString:word options:NSCaseInsensitiveSearch | NSDiacriticInsensitiveSearch];
        if (range.location != NSNotFound) [highlight addAttribute:NSForegroundColorAttributeName value:Color(0x075E54) range:range];
    }
    cell.detailTextLabel.attributedText = highlight;
    cell.detailTextLabel.numberOfLines = 2;
    cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    [self.search resignFirstResponder];
    if (self.openMatch) self.openMatch(self.matches[indexPath.row]);
}
@end

@interface RetroChatController : UIViewController <UITableViewDataSource, UITableViewDelegate,
    UIDocumentPickerDelegate, QLPreviewControllerDataSource, QLPreviewControllerDelegate>
@property (nonatomic, copy) NSString *accountPath;
@property (nonatomic, copy) NSString *chat;
@property (nonatomic, copy) NSArray<NSDictionary *> *messages;
@property (nonatomic, strong) UITableView *table;
@property (nonatomic, strong) UITextField *draft;
@property (nonatomic, strong) UIButton *send;
@property (nonatomic, strong) UIButton *attach;
@property (nonatomic, strong) NSLayoutConstraint *composerBottom;
@property (nonatomic, strong) NSTimer *timer;
@property (nonatomic) BOOL sending;
@property (nonatomic) BOOL readingHistory;
@property (nonatomic) BOOL moreLocal;
@property (nonatomic) int historyLimit;
@property (nonatomic, strong) NSDate *lastHistoryRequest;
@property (nonatomic, copy) NSString *attachmentKind;
@property (nonatomic, strong) NSURL *previewURL;
@property (nonatomic) BOOL downloading;
@property (nonatomic, copy) NSString *lastReadID;
@property (nonatomic, copy) NSString *historyAnchor;
@property (nonatomic, strong) UIBarButtonItem *olderButton;
@end

@implementation RetroChatController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.historyLimit = 60;
    self.olderButton = [[UIBarButtonItem alloc] initWithTitle:@"Mais antigas"
        style:UIBarButtonItemStylePlain target:self action:@selector(loadOlder)];
    UIBarButtonItem *search = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemSearch
        target:self action:@selector(searchConversation)];
    search.accessibilityLabel = @"Buscar na conversa";
    self.navigationItem.rightBarButtonItems = @[search, self.olderButton];
    self.view.backgroundColor = Color(0xECE5DD);
    self.table = [[UITableView alloc] initWithFrame:CGRectZero style:UITableViewStylePlain];
    self.table.translatesAutoresizingMaskIntoConstraints = NO;
    self.table.backgroundColor = self.view.backgroundColor;
    self.table.separatorStyle = UITableViewCellSeparatorStyleNone;
    self.table.rowHeight = UITableViewAutomaticDimension;
    self.table.estimatedRowHeight = 64;
    self.table.keyboardDismissMode = UIScrollViewKeyboardDismissModeInteractive;
    self.table.dataSource = self;
    self.table.delegate = self;
    [self.view addSubview:self.table];

    self.draft = [[UITextField alloc] init];
    self.draft.placeholder = @"Mensagem";
    self.draft.borderStyle = UITextBorderStyleRoundedRect;
    self.draft.returnKeyType = UIReturnKeySend;
    self.draft.accessibilityLabel = @"Mensagem de texto";
    [self.draft addTarget:self action:@selector(sendMessage) forControlEvents:UIControlEventEditingDidEndOnExit];
    self.send = [UIButton buttonWithType:UIButtonTypeSystem];
    self.send.tintColor = Color(0x075E54);
    [self.send setTitle:@"Enviar" forState:UIControlStateNormal];
    [self.send addTarget:self action:@selector(sendMessage) forControlEvents:UIControlEventTouchUpInside];
    [self.send setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];

    self.attach = [UIButton buttonWithType:UIButtonTypeSystem];
    [self.attach setImage:MenuIcon(1) forState:UIControlStateNormal];
    self.attach.accessibilityLabel = @"Anexar arquivo";
    [self.attach addTarget:self action:@selector(chooseAttachment) forControlEvents:UIControlEventTouchUpInside];
    UIStackView *composer = [[UIStackView alloc] initWithArrangedSubviews:@[self.attach, self.draft, self.send]];
    composer.translatesAutoresizingMaskIntoConstraints = NO;
    composer.spacing = 10;
    composer.layoutMarginsRelativeArrangement = YES;
    composer.layoutMargins = UIEdgeInsetsMake(7, 12, 7, 12);
    [self.view addSubview:composer];
    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    self.composerBottom = [composer.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor];
    [NSLayoutConstraint activateConstraints:@[
        [self.table.topAnchor constraintEqualToAnchor:safe.topAnchor],
        [self.table.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor],
        [self.table.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor],
        [self.table.bottomAnchor constraintEqualToAnchor:composer.topAnchor],
        [composer.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor],
        [composer.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor],
        self.composerBottom,
        [self.attach.widthAnchor constraintEqualToConstant:32],
        [self.draft.heightAnchor constraintGreaterThanOrEqualToConstant:36],
        [self.send.widthAnchor constraintGreaterThanOrEqualToConstant:50]
    ]];
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(moveComposer:)
                                                 name:UIKeyboardWillChangeFrameNotification object:nil];
}

- (void)dealloc { [[NSNotificationCenter defaultCenter] removeObserver:self]; }

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    [self refresh];
    self.timer = [NSTimer scheduledTimerWithTimeInterval:0.6 target:self selector:@selector(refresh) userInfo:nil repeats:YES];
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [self.timer invalidate];
    self.timer = nil;
    [self.view endEditing:YES];
}

- (void)moveComposer:(NSNotification *)notice {
    if (!self.view.window) return;
    CGRect keyboard = [notice.userInfo[UIKeyboardFrameEndUserInfoKey] CGRectValue];
    keyboard = [self.view convertRect:keyboard fromView:nil];
    CGFloat overlap = MAX(0, CGRectGetMaxY(self.view.bounds) - CGRectGetMinY(keyboard));
    self.composerBottom.constant = -MAX(0, overlap - self.view.safeAreaInsets.bottom);
    NSTimeInterval duration = [notice.userInfo[UIKeyboardAnimationDurationUserInfoKey] doubleValue];
    UIViewAnimationOptions curve = [notice.userInfo[UIKeyboardAnimationCurveUserInfoKey] unsignedIntegerValue] << 16;
    [UIView animateWithDuration:duration delay:0 options:curve animations:^{ [self.view layoutIfNeeded]; } completion:nil];
}

- (void)refresh {
    NSDictionary *snapshot = Snapshot(self.accountPath);
    BOOL connected = [snapshot[@"state"] isEqualToString:@"connected"];
    self.send.enabled = !self.sending && connected;
    self.attach.enabled = !self.sending && connected;
    self.olderButton.title = self.historyAnchor.length ? @"Recentes" : @"Mais antigas";
    self.olderButton.enabled = self.historyAnchor.length || (self.historyLimit < 1000 &&
        (self.moreLocal || (connected && self.messages.count > 0 &&
                            (!self.lastHistoryRequest || [self.lastHistoryRequest timeIntervalSinceNow] < -20))));
    if (self.readingHistory) return;
    self.readingHistory = YES;
    NSString *path = self.accountPath;
    NSString *chat = self.chat;
    NSString *anchor = self.historyAnchor ?: @"";
    int limit = self.historyLimit;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSDictionary *history;
        if (anchor.length) {
            NSArray *context = DecodeJSON(ReadLinkHistoryAround((char *)path.fileSystemRepresentation,
                (char *)chat.UTF8String, (char *)anchor.UTF8String));
            history = context ? @{@"messages": context, @"more": @NO} : nil;
        } else {
            history = DecodeJSON(ReadLinkHistory((char *)path.fileSystemRepresentation, (char *)chat.UTF8String, limit));
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            self.readingHistory = NO;
            if (!history || limit != self.historyLimit || ![anchor isEqualToString:self.historyAnchor ?: @""]) return;
            self.moreLocal = [history[@"more"] boolValue];
            NSArray *loaded = history[@"messages"];
            NSDictionary *last = loaded.lastObject;
            NSString *messageID = last[@"id"];
            if (messageID.length && ![self.lastReadID isEqualToString:messageID] &&
                self.view.window && !self.presentedViewController &&
                [UIApplication sharedApplication].applicationState == UIApplicationStateActive) {
                self.lastReadID = messageID;
                long long until = [last[@"time"] longLongValue];
                dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
                    MarkLinkChatRead((char *)path.fileSystemRepresentation, (char *)chat.UTF8String, until);
                });
            }
            if ([self.messages isEqualToArray:loaded]) return;
            NSIndexPath *visible = self.table.indexPathsForVisibleRows.firstObject;
            NSDictionary *previous = self.messages.count ? self.messages.firstObject : nil;
            NSUInteger added = previous ? [loaded indexOfObject:previous] : NSNotFound;
            self.messages = loaded;
            [self.table reloadData];
            if (!loaded.count) return;
            if (anchor.length) {
                NSUInteger hit = [loaded indexOfObjectPassingTest:^BOOL(NSDictionary *item, NSUInteger index, BOOL *stop) {
                    return [item[@"id"] isEqualToString:anchor];
                }];
                if (hit != NSNotFound) [self.table scrollToRowAtIndexPath:[NSIndexPath indexPathForRow:hit inSection:0]
                    atScrollPosition:UITableViewScrollPositionMiddle animated:NO];
                return;
            }
            BOOL prepended = added != NSNotFound && added > 0 && visible;
            NSUInteger target = prepended ? MIN(visible.row + added, loaded.count - 1) : loaded.count - 1;
            [self.table scrollToRowAtIndexPath:[NSIndexPath indexPathForRow:target inSection:0]
                atScrollPosition:prepended ? UITableViewScrollPositionTop : UITableViewScrollPositionBottom animated:NO];
        });
    });
}

- (void)notice:(NSString *)message {
    if (!self.view.window || self.presentedViewController) return;
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"RetroZap"
        message:message preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)chooseAttachment {
    if (!self.attach.enabled) return;
    [self.view endEditing:YES];
    UIAlertController *choices = [UIAlertController alertControllerWithTitle:@"Enviar anexo" message:nil
                                                                preferredStyle:UIAlertControllerStyleActionSheet];
    NSDictionary *types = @{@"image": @[@"public.jpeg", @"public.png"], @"document": @[@"public.data"],
                            @"sticker": @[@"public.data"]};
    NSArray *options = @[@[@"Imagem JPG ou PNG", @"image"], @[@"Documento", @"document"],
                         @[@"Figurinha WebP estática", @"sticker"]];
    __weak typeof(self) weakSelf = self;
    for (NSArray *option in options) {
        [choices addAction:[UIAlertAction actionWithTitle:option[0] style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
            RetroChatController *controller = weakSelf;
            if (!controller) return;
            controller.attachmentKind = option[1];
            UIDocumentPickerViewController *picker = [[UIDocumentPickerViewController alloc]
                initWithDocumentTypes:types[option[1]] inMode:UIDocumentPickerModeImport];
            picker.delegate = controller;
            [controller presentViewController:picker animated:YES completion:nil];
        }]];
    }
    [choices addAction:[UIAlertAction actionWithTitle:@"Cancelar" style:UIAlertActionStyleCancel handler:nil]];
    choices.popoverPresentationController.sourceView = self.attach;
    choices.popoverPresentationController.sourceRect = self.attach.bounds;
    [self presentViewController:choices animated:YES completion:nil];
}

- (void)documentPicker:(UIDocumentPickerViewController *)controller didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    NSURL *file = urls.firstObject;
    NSString *kind = self.attachmentKind;
    self.attachmentKind = nil;
    if (!file || !kind || self.sending) return;
    self.sending = YES;
    self.send.enabled = NO;
    self.attach.enabled = NO;
    self.navigationItem.prompt = @"Enviando anexo…";
    NSString *path = self.accountPath;
    NSString *chat = self.chat;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        BOOL access = [file startAccessingSecurityScopedResource];
        char *raw = SendLinkAttachment((char *)path.fileSystemRepresentation, (char *)chat.UTF8String,
                                       (char *)file.fileSystemRepresentation, (char *)kind.UTF8String);
        if (access) [file stopAccessingSecurityScopedResource];
        NSString *error = raw ? [NSString stringWithUTF8String:raw] : nil;
        free(raw);
        dispatch_async(dispatch_get_main_queue(), ^{
            self.sending = NO;
            self.navigationItem.prompt = nil;
            if (error) [self notice:error];
            [self refresh];
        });
    });
}

- (NSInteger)numberOfPreviewItemsInPreviewController:(QLPreviewController *)controller {
    return self.previewURL ? 1 : 0;
}

- (id<QLPreviewItem>)previewController:(QLPreviewController *)controller previewItemAtIndex:(NSInteger)index {
    return self.previewURL;
}

- (void)discardPreview {
    NSURL *folder = [self.previewURL URLByDeletingLastPathComponent];
    if ([folder.lastPathComponent hasPrefix:@"retrozap-media-"]) {
        [[NSFileManager defaultManager] removeItemAtURL:folder error:NULL];
    }
    self.previewURL = nil;
}

- (void)previewControllerDidDismiss:(QLPreviewController *)controller { [self discardPreview]; }

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    NSDictionary *entry = self.messages[indexPath.row];
    if (![entry[@"kind"] length] || self.downloading) return;
    [self.view endEditing:YES];
    self.downloading = YES;
    self.navigationItem.prompt = @"Baixando anexo…";
    NSString *path = self.accountPath;
    NSString *chat = self.chat;
    NSString *idValue = entry[@"id"];
    NSURL *cache = [[[NSFileManager defaultManager] URLsForDirectory:NSCachesDirectory inDomains:NSUserDomainMask] firstObject];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        char *file = NULL;
        char *raw = cache ? DownloadLinkAttachment((char *)path.fileSystemRepresentation, (char *)chat.UTF8String,
                    (char *)idValue.UTF8String, (char *)cache.fileSystemRepresentation, &file) : NULL;
        NSString *error = raw ? [NSString stringWithUTF8String:raw] : nil;
        NSURL *preview = file ? [NSURL fileURLWithPath:[NSString stringWithUTF8String:file]] : nil;
        free(raw);
        free(file);
        dispatch_async(dispatch_get_main_queue(), ^{
            self.downloading = NO;
            self.navigationItem.prompt = nil;
            if (!preview) { [self notice:error ?: @"Não foi possível abrir o anexo."]; return; }
            self.previewURL = preview;
            if (!self.view.window || self.presentedViewController) { [self discardPreview]; return; }
            if ([QLPreviewController canPreviewItem:preview]) {
                QLPreviewController *viewer = [[QLPreviewController alloc] init];
                viewer.dataSource = self;
                viewer.delegate = self;
                [self presentViewController:viewer animated:YES completion:nil];
            } else {
                UIActivityViewController *share = [[UIActivityViewController alloc] initWithActivityItems:@[preview] applicationActivities:nil];
                share.popoverPresentationController.sourceView = self.view;
                share.popoverPresentationController.sourceRect = CGRectMake(CGRectGetMidX(self.view.bounds), CGRectGetMidY(self.view.bounds), 1, 1);
                __weak typeof(self) weakSelf = self;
                share.completionWithItemsHandler = ^(UIActivityType type, BOOL completed, NSArray *items, NSError *error) {
                    [weakSelf discardPreview];
                };
                [self presentViewController:share animated:YES completion:nil];
            }
        });
    });
}

- (void)loadOlder {
    if (self.historyAnchor.length) {
        self.historyAnchor = nil;
        self.historyLimit = 60;
        [self refresh];
        return;
    }
    self.historyLimit = MIN(1000, self.historyLimit + 50);
    if (self.moreLocal) {
        [self refresh];
        return;
    }
    self.lastHistoryRequest = [NSDate date];
    self.olderButton.enabled = NO;
    self.navigationItem.prompt = @"Solicitando histórico ao celular…";
    NSString *path = self.accountPath;
    NSString *chat = self.chat;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        char *raw = RequestLinkHistory((char *)path.fileSystemRepresentation, (char *)chat.UTF8String);
        NSString *error = raw ? [NSString stringWithUTF8String:raw] : nil;
        free(raw);
        dispatch_async(dispatch_get_main_queue(), ^{
            self.navigationItem.prompt = error ?: @"Pedido enviado ao celular";
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
                self.navigationItem.prompt = nil;
            });
            [self refresh];
        });
    });
}

- (void)searchConversation {
    RetroSearchController *controller = [[RetroSearchController alloc] initWithStyle:UITableViewStylePlain];
    controller.accountPath = self.accountPath;
    controller.chat = self.chat;
    __weak typeof(self) weakSelf = self;
    controller.openMatch = ^(NSDictionary *result) {
        RetroChatController *chat = weakSelf;
        chat.historyAnchor = result[@"id"];
        [chat.navigationController popViewControllerAnimated:YES];
    };
    [self.navigationController pushViewController:controller animated:YES];
}

- (void)sendMessage {
    NSString *text = [self.draft.text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (!self.send.enabled || text.length == 0) return;
    self.sending = YES;
    self.send.enabled = NO;
    NSString *accountPath = self.accountPath;
    NSString *chat = self.chat;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        char *raw = SendLinkText((char *)accountPath.fileSystemRepresentation, (char *)chat.UTF8String, (char *)text.UTF8String);
        NSString *error = raw ? [NSString stringWithUTF8String:raw] : nil;
        free(raw);
        dispatch_async(dispatch_get_main_queue(), ^{
            self.sending = NO;
            if (!error && [[self.draft.text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] isEqualToString:text]) {
                self.draft.text = @"";
            }
            if (error && self.view.window) {
                UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Mensagem"
                    message:error preferredStyle:UIAlertControllerStyleAlert];
                [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
                [self presentViewController:alert animated:YES completion:nil];
            }
            [self refresh];
        });
    });
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section { return self.messages.count; }

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    NSDictionary *entry = self.messages[indexPath.row];
    BOOL outgoing = [entry[@"outgoing"] boolValue];
    BOOL attachment = [entry[@"kind"] length] > 0;
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    cell.selectionStyle = attachment ? UITableViewCellSelectionStyleDefault : UITableViewCellSelectionStyleNone;
    cell.backgroundColor = [UIColor clearColor];
    UILabel *body = [[UILabel alloc] init];
    body.text = attachment ? [entry[@"text"] stringByAppendingString:@"\nToque para abrir"] : entry[@"text"];
    body.numberOfLines = 0;
    body.font = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
    UILabel *sender = [[UILabel alloc] init];
    sender.text = entry[@"sender"];
    sender.hidden = outgoing || sender.text.length == 0;
    sender.textColor = Color(0x075E54);
    sender.font = [UIFont systemFontOfSize:12 weight:UIFontWeightSemibold];
    UILabel *time = [[UILabel alloc] init];
    time.text = MessageTime(entry[@"time"]);
    time.textColor = Color(0x52615E);
    time.font = [UIFont preferredFontForTextStyle:UIFontTextStyleCaption2];
    time.textAlignment = NSTextAlignmentRight;
    UIStackView *tile = [[UIStackView alloc] initWithArrangedSubviews:@[sender, body, time]];
    tile.axis = UILayoutConstraintAxisVertical;
    tile.spacing = 3;
    tile.layoutMarginsRelativeArrangement = YES;
    tile.layoutMargins = UIEdgeInsetsMake(7, 10, 5, 10);
    tile.translatesAutoresizingMaskIntoConstraints = NO;
    UIView *bubble = [[UIView alloc] init];
    bubble.translatesAutoresizingMaskIntoConstraints = NO;
    bubble.backgroundColor = outgoing ? Color(0xDCF8C6) : [UIColor whiteColor];
    bubble.layer.cornerRadius = 11;
    if ([entry[@"id"] isEqualToString:self.historyAnchor]) {
        bubble.layer.borderColor = Color(0x128C7E).CGColor;
        bubble.layer.borderWidth = 1.5;
    }
    [cell.contentView addSubview:bubble];
    [bubble addSubview:tile];
    [NSLayoutConstraint activateConstraints:@[
        [bubble.topAnchor constraintEqualToAnchor:cell.contentView.topAnchor constant:3],
        [bubble.bottomAnchor constraintEqualToAnchor:cell.contentView.bottomAnchor constant:-3],
        [bubble.widthAnchor constraintLessThanOrEqualToAnchor:cell.contentView.widthAnchor multiplier:0.82],
        outgoing ? [bubble.trailingAnchor constraintEqualToAnchor:cell.contentView.trailingAnchor constant:-12]
                 : [bubble.leadingAnchor constraintEqualToAnchor:cell.contentView.leadingAnchor constant:12],
        [tile.topAnchor constraintEqualToAnchor:bubble.topAnchor],
        [tile.bottomAnchor constraintEqualToAnchor:bubble.bottomAnchor],
        [tile.leadingAnchor constraintEqualToAnchor:bubble.leadingAnchor],
        [tile.trailingAnchor constraintEqualToAnchor:bubble.trailingAnchor]
    ]];
    return cell;
}
@end

@interface RetroHomeController : UIViewController <UITableViewDataSource, UITableViewDelegate, UISearchBarDelegate>
@property (nonatomic, strong) UITableView *table;
@property (nonatomic, strong) UILabel *hint;
@property (nonatomic, strong) UILabel *linkStatus;
@property (nonatomic, strong) UIImageView *qr;
@property (nonatomic, strong) UIButton *connect;
@property (nonatomic, strong) UIStackView *linkPanel;
@property (nonatomic, strong) NSTimer *timer;
@property (nonatomic, copy) NSArray<NSDictionary *> *accounts;
@property (nonatomic, copy) NSString *activeID;
@property (nonatomic, copy) NSString *activePath;
@property (nonatomic, copy) NSArray<NSDictionary *> *rows;
@property (nonatomic, copy) NSString *renderedQR;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSString *> *paths;
@property (nonatomic) BOOL showingAccounts;
@property (nonatomic) BOOL showingArchived;
@property (nonatomic) BOOL chatActionPending;
@property (nonatomic) NSUInteger chatRevision;
@property (nonatomic, copy) NSArray<NSDictionary *> *storedChats;
@property (nonatomic) BOOL readingChats;
@property (nonatomic, copy) NSDictionary<NSString *, NSNumber *> *accountUnread;
@property (nonatomic) BOOL readingAccountUnread;
@property (nonatomic, strong) UISearchBar *searchEntry;
- (void)openNotice:(NSDictionary *)notice;
@end

@implementation RetroHomeController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = Color(0xF5F7F6);
    self.view.tintColor = Color(0x075E54);
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    self.accounts = [defaults arrayForKey:@"RetroZapAccounts"] ?:
        @[@{@"id": @"principal", @"name": @"Conta principal"}];
    self.paths = [NSMutableDictionary dictionary];
    self.activeID = [defaults stringForKey:@"RetroZapActiveAccount"] ?: @"principal";
    [self prepareLayout];
    for (NSDictionary *entry in self.accounts) {
        if (![entry[@"id"] isEqualToString:self.activeID] && [entry[@"linked"] boolValue]) {
            NSString *path = [self pathForAccount:entry[@"id"]];
            if (path) StartLinkSession((char *)path.fileSystemRepresentation);
        }
    }
    [self openAccount:self.activeID];
}

- (void)prepareLayout {
    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    self.table = [[UITableView alloc] initWithFrame:CGRectZero style:UITableViewStylePlain];
    self.table.translatesAutoresizingMaskIntoConstraints = NO;
    self.table.backgroundColor = Color(0xF5F7F6);
    self.table.rowHeight = 62;
    self.table.tableFooterView = [[UIView alloc] initWithFrame:CGRectZero];
    self.table.dataSource = self;
    self.table.delegate = self;
    self.table.allowsMultipleSelectionDuringEditing = YES;
    [self.table addGestureRecognizer:[[UILongPressGestureRecognizer alloc] initWithTarget:self
        action:@selector(longPressConversation:)]];
    [self.view addSubview:self.table];
    self.searchEntry = [[UISearchBar alloc] initWithFrame:CGRectMake(0, 0, 320, 48)];
    self.searchEntry.searchBarStyle = UISearchBarStyleMinimal;
    self.searchEntry.placeholder = @"Buscar mensagens";
    self.searchEntry.delegate = self;
    self.hint = [[UILabel alloc] init];
    self.hint.text = @"Aguardando histórico do celular. Toque em Nova para iniciar uma conversa.";
    self.hint.textColor = Color(0x52615E);
    self.hint.textAlignment = NSTextAlignmentCenter;
    self.hint.numberOfLines = 0;
    self.table.backgroundView = self.hint;

    self.linkStatus = [[UILabel alloc] init];
    self.linkStatus.textAlignment = NSTextAlignmentCenter;
    self.linkStatus.numberOfLines = 0;
    self.qr = [[UIImageView alloc] init];
    self.qr.contentMode = UIViewContentModeScaleAspectFit;
    self.qr.layer.magnificationFilter = kCAFilterNearest;
    [self.qr.widthAnchor constraintEqualToConstant:228].active = YES;
    NSLayoutConstraint *height = [self.qr.heightAnchor constraintEqualToAnchor:self.qr.widthAnchor];
    height.priority = 999;
    height.active = YES;
    self.connect = [UIButton buttonWithType:UIButtonTypeSystem];
    [self.connect setTitle:@"Conectar" forState:UIControlStateNormal];
    [self.connect addTarget:self action:@selector(connectActive) forControlEvents:UIControlEventTouchUpInside];
    self.linkPanel = [[UIStackView alloc] initWithArrangedSubviews:@[self.linkStatus, self.qr, self.connect]];
    self.linkPanel.translatesAutoresizingMaskIntoConstraints = NO;
    self.linkPanel.axis = UILayoutConstraintAxisVertical;
    self.linkPanel.alignment = UIStackViewAlignmentCenter;
    self.linkPanel.spacing = 13;
    [self.view addSubview:self.linkPanel];

    UIView *floating = [[UIView alloc] init];
    floating.translatesAutoresizingMaskIntoConstraints = NO;
    floating.backgroundColor = [UIColor whiteColor];
    floating.layer.cornerRadius = 22;
    floating.layer.shadowColor = Color(0x075E54).CGColor;
    floating.layer.shadowOpacity = 0.17;
    floating.layer.shadowRadius = 10;
    floating.layer.shadowOffset = CGSizeMake(0, 4);
    [self.view addSubview:floating];

    NSArray *names = @[@"Conversas", @"Nova", @"Contas"];
    NSArray *selectors = @[NSStringFromSelector(@selector(showChats)), NSStringFromSelector(@selector(newChat)),
                           NSStringFromSelector(@selector(showAccounts))];
    UIStackView *menu = [[UIStackView alloc] init];
    menu.translatesAutoresizingMaskIntoConstraints = NO;
    menu.distribution = UIStackViewDistributionFillEqually;
    [floating addSubview:menu];
    for (NSUInteger index = 0; index < names.count; index++) {
        UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
        button.tintColor = Color(0x075E54);
        button.accessibilityLabel = names[index];
        [button addTarget:self action:NSSelectorFromString(selectors[index]) forControlEvents:UIControlEventTouchUpInside];
        UIImageView *icon = [[UIImageView alloc] initWithImage:MenuIcon(index)];
        UILabel *label = [[UILabel alloc] init];
        label.text = names[index];
        label.font = [UIFont systemFontOfSize:11 weight:UIFontWeightSemibold];
        label.textColor = Color(0x075E54);
        UIStackView *item = [[UIStackView alloc] initWithArrangedSubviews:@[icon, label]];
        item.translatesAutoresizingMaskIntoConstraints = NO;
        item.userInteractionEnabled = NO;
        item.axis = UILayoutConstraintAxisVertical;
        item.alignment = UIStackViewAlignmentCenter;
        item.spacing = 2;
        [button addSubview:item];
        [NSLayoutConstraint activateConstraints:@[
            [item.centerXAnchor constraintEqualToAnchor:button.centerXAnchor],
            [item.centerYAnchor constraintEqualToAnchor:button.centerYAnchor]
        ]];
        [menu addArrangedSubview:button];
    }
    [NSLayoutConstraint activateConstraints:@[
        [floating.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:23],
        [floating.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-23],
        [floating.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor constant:-10],
        [floating.heightAnchor constraintEqualToConstant:55],
        [menu.leadingAnchor constraintEqualToAnchor:floating.leadingAnchor],
        [menu.trailingAnchor constraintEqualToAnchor:floating.trailingAnchor],
        [menu.topAnchor constraintEqualToAnchor:floating.topAnchor],
        [menu.bottomAnchor constraintEqualToAnchor:floating.bottomAnchor],
        [self.table.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor],
        [self.table.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor],
        [self.table.topAnchor constraintEqualToAnchor:safe.topAnchor],
        [self.table.bottomAnchor constraintEqualToAnchor:floating.topAnchor constant:-9],
        [self.linkPanel.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:16],
        [self.linkPanel.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-16],
        [self.linkPanel.centerYAnchor constraintEqualToAnchor:self.table.centerYAnchor],
        [self.linkStatus.widthAnchor constraintLessThanOrEqualToAnchor:self.linkPanel.widthAnchor]
    ]];
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    [self refresh];
    self.timer = [NSTimer scheduledTimerWithTimeInterval:0.6 target:self selector:@selector(refresh) userInfo:nil repeats:YES];
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [self.timer invalidate];
    self.timer = nil;
}

- (void)openAccount:(NSString *)account {
    self.activeID = account;
    self.storedChats = nil;
    self.activePath = [self pathForAccount:account];
    [[NSUserDefaults standardUserDefaults] setObject:account forKey:@"RetroZapActiveAccount"];
    [self connectActive];
    [self showChats];
}

- (NSString *)pathForAccount:(NSString *)account {
    NSString *path = self.paths[account];
    if (!path) {
        path = AccountPath(account);
        if (path) self.paths[account] = path;
    }
    return path;
}

- (void)connectActive {
    if (self.activePath) StartLinkSession((char *)self.activePath.fileSystemRepresentation);
}

- (void)showChats {
    [self.table setEditing:NO animated:NO];
    self.showingAccounts = NO;
    self.showingArchived = NO;
    [self refresh];
}

- (void)showAccounts {
    [self.table setEditing:NO animated:NO];
    self.showingAccounts = YES;
    self.showingArchived = NO;
    [self refresh];
}

- (void)showArchived {
    self.showingArchived = YES;
    [self refresh];
}

- (void)addAccount {
    NSDictionary *entry = @{@"id": [NSUUID UUID].UUIDString,
                            @"name": [NSString stringWithFormat:@"Conta %lu", (unsigned long)self.accounts.count + 1]};
    self.accounts = [self.accounts arrayByAddingObject:entry];
    [[NSUserDefaults standardUserDefaults] setObject:self.accounts forKey:@"RetroZapAccounts"];
    [self openAccount:entry[@"id"]];
}

- (void)refresh {
    NSDictionary *snapshot = self.activePath ? Snapshot(self.activePath) : @{};
    NSString *state = snapshot[@"state"];
    NSMutableArray *saved = nil;
    for (NSUInteger index = 0; index < self.accounts.count; index++) {
        NSDictionary *entry = self.accounts[index];
        NSString *path = self.paths[entry[@"id"]];
        if (![entry[@"linked"] boolValue] && path && [Snapshot(path)[@"state"] isEqualToString:@"connected"]) {
            if (!saved) saved = [self.accounts mutableCopy];
            NSMutableDictionary *linked = [entry mutableCopy];
            linked[@"linked"] = @YES;
            saved[index] = linked;
        }
    }
    if (saved) {
        self.accounts = saved;
        [[NSUserDefaults standardUserDefaults] setObject:saved forKey:@"RetroZapAccounts"];
    }
    NSMutableArray *rows = [NSMutableArray array];
    if (self.showingAccounts) {
        if (self.table.tableHeaderView) self.table.tableHeaderView = nil;
        self.title = @"Contas";
        [self requestAccountUnread];
        for (NSDictionary *entry in self.accounts) {
            NSString *path = [self pathForAccount:entry[@"id"]];
            NSString *status = path ? ConnectionText(Snapshot(path)[@"state"]) : @"Armazenamento indisponível";
            [rows addObject:@{@"id": entry[@"id"], @"title": entry[@"name"], @"subtitle": status,
                              @"unread": self.accountUnread[entry[@"id"]] ?: @0}];
        }
        [rows addObject:@{@"title": @"Adicionar conta", @"subtitle": @"Vincular pelo QR"}];
    } else {
        UIView *header = self.showingArchived ? nil : self.searchEntry;
        if (self.table.tableHeaderView != header) self.table.tableHeaderView = header;
        self.title = self.showingArchived ? @"Arquivadas" : @"Conversas";
        if (!self.showingArchived) {
            for (NSDictionary *entry in self.accounts) {
                if ([entry[@"id"] isEqualToString:self.activeID]) {
                    self.title = [@"Conversas · " stringByAppendingString:entry[@"name"]];
                    break;
                }
            }
        }
        [self requestChatPreviews];
        NSInteger archivedCount = 0;
        NSInteger archivedUnread = 0;
        for (NSDictionary *message in self.storedChats) {
            BOOL archived = [message[@"archived"] boolValue];
            if (archived) {
                archivedCount++;
                archivedUnread += [message[@"unread"] integerValue];
            }
            if (archived != self.showingArchived) continue;
            NSString *subtitle = [message[@"text"] length] ? message[@"text"] : @"Abra para ver a conversa";
            BOOL group = [message[@"chat"] hasSuffix:@"@g.us"];
            [rows addObject:@{@"chat": message[@"chat"], @"title": message[@"peer"],
                              @"subtitle": group ? [@"Grupo · " stringByAppendingString:subtitle] : subtitle,
                              @"time": MessageTime(message[@"time"]), @"unread": message[@"unread"] ?: @0}];
        }
        if (!self.showingArchived && archivedCount > 0) {
            NSString *subtitle = archivedCount == 1 ? @"1 conversa" :
                [NSString stringWithFormat:@"%ld conversas", (long)archivedCount];
            [rows insertObject:@{@"archive_folder": @YES, @"title": @"Arquivadas",
                                 @"subtitle": subtitle, @"unread": @(archivedUnread)} atIndex:0];
        }
    }
    BOOL needsLink = !self.showingAccounts && !self.showingArchived && rows.count == 0 && ![state isEqualToString:@"connected"];
    self.linkPanel.hidden = !needsLink;
    self.table.hidden = needsLink;
    self.hint.hidden = rows.count > 0 || self.showingAccounts;
    self.hint.text = self.showingArchived ? @"Nenhuma conversa arquivada." : ([snapshot[@"history_error"] boolValue]
        ? @"Não foi possível salvar parte do histórico."
        : @"Aguardando histórico do celular. Toque em Nova para iniciar uma conversa.");
    self.linkStatus.text = self.activePath ? ConnectionText(state) : @"Armazenamento indisponível.";
    self.connect.hidden = [snapshot[@"busy"] boolValue];
    NSString *code = needsLink ? snapshot[@"qr"] : nil;
    if (!code.length) {
        self.qr.hidden = YES;
        self.qr.image = nil;
        self.renderedQR = nil;
    } else if (![self.renderedQR isEqualToString:code]) {
        CIFilter *filter = [CIFilter filterWithName:@"CIQRCodeGenerator"];
        [filter setValue:[code dataUsingEncoding:NSUTF8StringEncoding] forKey:@"inputMessage"];
        CIImage *image = [filter.outputImage imageByApplyingTransform:CGAffineTransformMakeScale(6, 6)];
        if (image) {
            CGImageRef pixels = [[CIContext contextWithOptions:nil] createCGImage:image fromRect:image.extent];
            if (pixels) {
                self.qr.image = [UIImage imageWithCGImage:pixels];
                CGImageRelease(pixels);
                self.qr.hidden = NO;
                self.renderedQR = code;
            }
        }
    }
    if (![self.rows isEqualToArray:rows]) {
        NSArray *selection = [self selectedConversationIDs];
        self.rows = rows;
        [self.table reloadData];
        if (self.table.isEditing && selection.count) {
            for (NSUInteger index = 0; index < rows.count; index++) {
                NSString *chat = rows[index][@"chat"];
                if (chat && [selection containsObject:chat]) {
                    [self.table selectRowAtIndexPath:[NSIndexPath indexPathForRow:index inSection:0]
                                          animated:NO scrollPosition:UITableViewScrollPositionNone];
                }
            }
        }
    }
    [self updateChatActions];
}

- (void)requestChatPreviews {
    if (self.readingChats || !self.activePath) return;
    self.readingChats = YES;
    NSString *path = self.activePath;
    NSUInteger revision = self.chatRevision;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSArray *chats = DecodeJSON(ReadLinkChats((char *)path.fileSystemRepresentation));
        dispatch_async(dispatch_get_main_queue(), ^{
            self.readingChats = NO;
            if ([self.activePath isEqualToString:path] && self.chatRevision == revision && chats) self.storedChats = chats;
        });
    });
}

- (NSArray<NSString *> *)selectedConversationIDs {
    NSMutableArray *ids = [NSMutableArray array];
    if (self.table.isEditing) {
        for (NSIndexPath *index in self.table.indexPathsForSelectedRows) {
            if (index.row < (NSInteger)self.rows.count && self.rows[index.row][@"chat"]) {
                [ids addObject:self.rows[index.row][@"chat"]];
            }
        }
    }
    return ids;
}

- (void)updateChatActions {
    if (self.showingAccounts) {
        self.navigationItem.leftBarButtonItem = nil;
        self.navigationItem.rightBarButtonItem = nil;
        return;
    }
    if (self.table.isEditing) {
        NSUInteger count = [self selectedConversationIDs].count;
        if (self.navigationItem.leftBarButtonItem.action != @selector(endChatSelection)) {
            self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc] initWithTitle:@"Concluir"
                style:UIBarButtonItemStylePlain target:self action:@selector(endChatSelection)];
        }
        NSString *title = count ? [NSString stringWithFormat:@"Ações (%lu)", (unsigned long)count] : @"Ações";
        if (self.navigationItem.rightBarButtonItem.action != @selector(selectedChatActions)) {
            self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithTitle:title
                style:UIBarButtonItemStyleDone target:self action:@selector(selectedChatActions)];
        }
        self.navigationItem.rightBarButtonItem.title = title;
        self.navigationItem.rightBarButtonItem.enabled = count > 0 && !self.chatActionPending;
        return;
    }
    if (!self.showingArchived) {
        self.navigationItem.leftBarButtonItem = nil;
    } else if (self.navigationItem.leftBarButtonItem.action != @selector(showChats)) {
        self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc] initWithTitle:@"Conversas"
            style:UIBarButtonItemStylePlain target:self action:@selector(showChats)];
    }
    BOOL hasChats = self.rows.count > 1 || (self.rows.count == 1 && self.rows.firstObject[@"chat"]);
    if (!hasChats) {
        self.navigationItem.rightBarButtonItem = nil;
    } else if (self.navigationItem.rightBarButtonItem.action != @selector(beginChatSelection)) {
        self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithTitle:@"Selecionar"
            style:UIBarButtonItemStylePlain target:self action:@selector(beginChatSelection)];
    }
    self.navigationItem.rightBarButtonItem.enabled = !self.chatActionPending;
}

- (void)beginChatSelection {
    [self.table setEditing:YES animated:YES];
    [self updateChatActions];
}

- (void)endChatSelection {
    [self.table setEditing:NO animated:YES];
    [self updateChatActions];
}

- (void)selectedChatActions {
    [self presentChatActions:[self selectedConversationIDs] title:@"Conversas selecionadas" anchor:self.navigationItem.rightBarButtonItem];
}

- (void)longPressConversation:(UILongPressGestureRecognizer *)press {
    if (press.state != UIGestureRecognizerStateBegan || self.table.isEditing || self.showingAccounts) return;
    NSIndexPath *index = [self.table indexPathForRowAtPoint:[press locationInView:self.table]];
    if (!index || index.row >= (NSInteger)self.rows.count) return;
    NSDictionary *row = self.rows[index.row];
    if (row[@"chat"]) [self presentChatActions:@[row[@"chat"]] title:row[@"title"] anchor:nil];
}

- (void)presentChatActions:(NSArray<NSString *> *)chats title:(NSString *)title anchor:(UIBarButtonItem *)anchor {
    if (chats.count == 0 || self.chatActionPending || self.presentedViewController) return;
    UIAlertController *menu = [UIAlertController alertControllerWithTitle:title message:nil preferredStyle:UIAlertControllerStyleActionSheet];
    NSString *archive = self.showingArchived ? @"restore" : @"archive";
    NSString *path = self.activePath;
    __weak typeof(self) weakSelf = self;
    [menu addAction:[UIAlertAction actionWithTitle:self.showingArchived ? @"Desarquivar" : @"Arquivar"
        style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) { [weakSelf applyChatAction:archive chats:chats path:path]; }]];
    [menu addAction:[UIAlertAction actionWithTitle:@"Excluir" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *action) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 450 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
            [weakSelf confirmChatDeletion:chats path:path];
        });
    }]];
    [menu addAction:[UIAlertAction actionWithTitle:@"Cancelar" style:UIAlertActionStyleCancel handler:nil]];
    if (anchor) {
        menu.popoverPresentationController.barButtonItem = anchor;
    } else {
        menu.popoverPresentationController.sourceView = self.table;
        menu.popoverPresentationController.sourceRect = CGRectMake(CGRectGetMidX(self.table.bounds), CGRectGetMidY(self.table.bounds), 1, 1);
    }
    [self presentViewController:menu animated:YES completion:nil];
}

- (void)confirmChatDeletion:(NSArray<NSString *> *)chats path:(NSString *)path {
    if (self.chatActionPending || self.presentedViewController || ![self.activePath isEqualToString:path]) return;
    NSString *title = chats.count == 1 ? @"Excluir conversa?" :
        [NSString stringWithFormat:@"Excluir %lu conversas?", (unsigned long)chats.count];
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:title
        message:@"O histórico selecionado será apagado deste iPod." preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"Cancelar" style:UIAlertActionStyleCancel handler:nil]];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:@"Excluir deste iPod" style:UIAlertActionStyleDestructive
        handler:^(UIAlertAction *action) { [weakSelf applyChatAction:@"delete" chats:chats path:path]; }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)applyChatAction:(NSString *)action chats:(NSArray<NSString *> *)chats path:(NSString *)path {
    if (self.chatActionPending || ![self.activePath isEqualToString:path] || chats.count == 0) return;
    NSData *encoded = [NSJSONSerialization dataWithJSONObject:chats options:0 error:NULL];
    if (!encoded) return;
    NSString *selection = [[NSString alloc] initWithData:encoded encoding:NSUTF8StringEncoding];
    NSUInteger revision = ++self.chatRevision;
    self.chatActionPending = YES;
    [self updateChatActions];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        char *raw = ApplyLinkChatAction((char *)path.fileSystemRepresentation, (char *)action.UTF8String,
                                        (char *)selection.UTF8String);
        NSString *error = raw ? [NSString stringWithUTF8String:raw] : nil;
        free(raw);
        NSArray *chats = error ? nil : DecodeJSON(ReadLinkChats((char *)path.fileSystemRepresentation));
        dispatch_async(dispatch_get_main_queue(), ^{
            self.chatActionPending = NO;
            if (![self.activePath isEqualToString:path] || self.chatRevision != revision) return;
            if (error && !self.presentedViewController) {
                UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"RetroZap" message:error
                    preferredStyle:UIAlertControllerStyleAlert];
                [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
                [self presentViewController:alert animated:YES completion:nil];
            }
            if (!error) {
                if (chats) self.storedChats = chats;
                [self endChatSelection];
            }
            [self refresh];
        });
    });
}

- (void)requestAccountUnread {
    if (self.readingAccountUnread) return;
    self.readingAccountUnread = YES;
    for (NSDictionary *entry in self.accounts) [self pathForAccount:entry[@"id"]];
    NSDictionary<NSString *, NSString *> *paths = [self.paths copy];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSMutableDictionary *counts = [NSMutableDictionary dictionary];
        for (NSString *accountID in paths) {
            counts[accountID] = @(ReadLinkUnread((char *)paths[accountID].fileSystemRepresentation));
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            self.readingAccountUnread = NO;
            self.accountUnread = counts;
        });
    });
}

- (void)newChat {
    if (!self.activePath) return;
    UIAlertController *prompt = [UIAlertController alertControllerWithTitle:@"Nova conversa"
        message:@"Informe o número com código do país e DDD." preferredStyle:UIAlertControllerStyleAlert];
    [prompt addTextFieldWithConfigurationHandler:^(UITextField *field) {
        field.keyboardType = UIKeyboardTypePhonePad;
        field.placeholder = @"+55 11 99999-0000";
    }];
    [prompt addAction:[UIAlertAction actionWithTitle:@"Cancelar" style:UIAlertActionStyleCancel handler:nil]];
    __weak typeof(self) weakSelf = self;
    __weak UIAlertController *weakPrompt = prompt;
    [prompt addAction:[UIAlertAction actionWithTitle:@"Abrir" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        NSString *number = weakPrompt.textFields.firstObject.text ?: @"";
        char *raw = NormalizeLinkRecipient((char *)number.UTF8String);
        if (raw) {
            NSString *chat = [NSString stringWithUTF8String:raw];
            free(raw);
            [weakSelf openChat:chat title:[@"+" stringByAppendingString:[chat componentsSeparatedByString:@"@"].firstObject]];
        } else {
            [weakSelf showInvalidNumber];
        }
    }]];
    [self presentViewController:prompt animated:YES completion:nil];
}

- (void)showInvalidNumber {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Número inválido"
        message:@"Inclua o código do país e o DDD." preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)openChat:(NSString *)chat title:(NSString *)title {
    RetroChatController *controller = [[RetroChatController alloc] init];
    controller.accountPath = self.activePath;
    controller.chat = chat;
    controller.title = title;
    [self.navigationController pushViewController:controller animated:YES];
}

- (void)searchAllChats {
    if (!self.activePath) return;
    RetroSearchController *search = [[RetroSearchController alloc] initWithStyle:UITableViewStylePlain];
    search.accountPath = self.activePath;
    NSString *path = self.activePath;
    __weak typeof(self) weakSelf = self;
    search.openMatch = ^(NSDictionary *result) {
        UINavigationController *navigation = weakSelf.navigationController;
        RetroChatController *chat = [[RetroChatController alloc] init];
        chat.accountPath = path;
        chat.chat = result[@"chat"];
        chat.title = result[@"peer"];
        chat.historyAnchor = result[@"id"];
        RetroHomeController *home = weakSelf;
        if (navigation && home) [navigation setViewControllers:@[home, chat] animated:YES];
    };
    [self.navigationController pushViewController:search animated:YES];
}

- (BOOL)searchBarShouldBeginEditing:(UISearchBar *)searchBar {
    [self searchAllChats];
    return NO;
}

- (void)openNotice:(NSDictionary *)notice {
    NSString *account = [self.paths allKeysForObject:notice[@"path"]].firstObject;
    if (!account || ![notice[@"chat"] length]) return;
    [self endChatSelection];
    if (![account isEqualToString:self.activeID]) [self openAccount:account];
    [self openChat:notice[@"chat"] title:notice[@"peer"]];
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section { return self.rows.count; }

- (BOOL)tableView:(UITableView *)tableView canEditRowAtIndexPath:(NSIndexPath *)indexPath {
    return !self.showingAccounts && self.rows[indexPath.row][@"chat"] != nil;
}

- (UITableViewCellEditingStyle)tableView:(UITableView *)tableView editingStyleForRowAtIndexPath:(NSIndexPath *)indexPath {
    return UITableViewCellEditingStyleNone;
}

- (NSIndexPath *)tableView:(UITableView *)tableView willSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    return tableView.isEditing && !self.rows[indexPath.row][@"chat"] ? nil : indexPath;
}

- (void)tableView:(UITableView *)tableView didDeselectRowAtIndexPath:(NSIndexPath *)indexPath {
    if (tableView.isEditing) [self updateChatActions];
}

- (UISwipeActionsConfiguration *)tableView:(UITableView *)tableView trailingSwipeActionsConfigurationForRowAtIndexPath:(NSIndexPath *)indexPath {
    NSString *chat = self.rows[indexPath.row][@"chat"];
    if (self.showingAccounts || self.chatActionPending || tableView.isEditing || !chat) return nil;
    NSString *path = self.activePath;
    NSString *action = self.showingArchived ? @"restore" : @"archive";
    __weak typeof(self) weakSelf = self;
    UIContextualAction *archive = [UIContextualAction contextualActionWithStyle:UIContextualActionStyleNormal
        title:self.showingArchived ? @"Desarquivar" : @"Arquivar"
        handler:^(UIContextualAction *item, UIView *view, void (^completion)(BOOL)) {
            completion(YES);
            [weakSelf applyChatAction:action chats:@[chat] path:path];
        }];
    archive.backgroundColor = Color(0x128C7E);
    UIContextualAction *trash = [UIContextualAction contextualActionWithStyle:UIContextualActionStyleDestructive
        title:@"Excluir" handler:^(UIContextualAction *item, UIView *view, void (^completion)(BOOL)) {
            completion(YES);
            [weakSelf confirmChatDeletion:@[chat] path:path];
        }];
    UISwipeActionsConfiguration *configuration = [UISwipeActionsConfiguration configurationWithActions:@[archive, trash]];
    configuration.performsFirstActionWithFullSwipe = NO;
    return configuration;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    NSDictionary *row = self.rows[indexPath.row];
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"conversation"];
    if (!cell) cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"conversation"];
    cell.textLabel.text = row[@"title"];
    NSString *time = row[@"time"];
    cell.detailTextLabel.text = time.length ? [NSString stringWithFormat:@"%@  ·  %@", time, row[@"subtitle"]] : row[@"subtitle"];
    cell.detailTextLabel.textColor = Color(0x52615E);
    NSInteger unread = [row[@"unread"] integerValue];
    cell.accessoryView = nil;
    cell.accessoryType = self.showingAccounts && [row[@"id"] isEqualToString:self.activeID]
        ? UITableViewCellAccessoryCheckmark : UITableViewCellAccessoryDisclosureIndicator;
    if (unread > 0) {
        UILabel *badge = [[UILabel alloc] initWithFrame:CGRectMake(0, 0, 29, 24)];
        badge.text = unread > 99 ? @"99+" : [NSString stringWithFormat:@"%ld", (long)unread];
        badge.font = [UIFont systemFontOfSize:11 weight:UIFontWeightSemibold];
        badge.textColor = [UIColor whiteColor];
        badge.backgroundColor = Color(0x075E54);
        badge.textAlignment = NSTextAlignmentCenter;
        badge.layer.cornerRadius = 12;
        badge.layer.masksToBounds = YES;
        badge.accessibilityLabel = [NSString stringWithFormat:@"%ld não lidas", (long)unread];
        cell.accessoryView = badge;
    }
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    if (tableView.isEditing) {
        [self updateChatActions];
        return;
    }
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    NSDictionary *row = self.rows[indexPath.row];
    if (self.showingAccounts) {
        if (row[@"id"]) [self openAccount:row[@"id"]];
        else [self addAccount];
    } else if ([row[@"archive_folder"] boolValue]) {
        [self showArchived];
    } else {
        [self openChat:row[@"chat"] title:row[@"title"]];
    }
}
@end

@interface RetroNavigationController : UINavigationController
@property (nonatomic, strong) NSTimer *noticeTimer;
@property (nonatomic, strong) UIButton *noticeButton;
@property (nonatomic, copy) NSDictionary *currentNotice;
@property (nonatomic) unsigned long long lastSequence;
@end

@implementation RetroNavigationController

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    if (!self.noticeTimer) {
        self.noticeTimer = [NSTimer scheduledTimerWithTimeInterval:0.5 target:self
            selector:@selector(pollNotices) userInfo:nil repeats:YES];
    }
}

- (void)viewDidDisappear:(BOOL)animated {
    [super viewDidDisappear:animated];
    [self.noticeTimer invalidate];
    self.noticeTimer = nil;
    [self.noticeButton removeFromSuperview];
    self.noticeButton = nil;
}

- (void)pollNotices {
    if ([UIApplication sharedApplication].applicationState != UIApplicationStateActive) return;
    NSDictionary *notice = DecodeJSON(ReadLatestLinkNotice());
    unsigned long long sequence = [notice[@"sequence"] unsignedLongLongValue];
    if (sequence <= self.lastSequence) return;
    self.lastSequence = sequence;
    if ([self.topViewController isKindOfClass:[RetroChatController class]]) {
        RetroChatController *chat = (RetroChatController *)self.topViewController;
        if ([chat.chat isEqualToString:notice[@"chat"]] && [chat.accountPath isEqualToString:notice[@"path"]]) return;
    }
    [self.noticeButton removeFromSuperview];
    self.currentNotice = notice;
    UIButton *banner = [UIButton buttonWithType:UIButtonTypeSystem];
    self.noticeButton = banner;
    banner.translatesAutoresizingMaskIntoConstraints = NO;
    banner.backgroundColor = Color(0x075E54);
    banner.layer.cornerRadius = 13;
    banner.tintColor = UIColor.whiteColor;
    banner.titleLabel.numberOfLines = 2;
    banner.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    banner.titleLabel.textAlignment = NSTextAlignmentLeft;
    banner.contentHorizontalAlignment = UIControlContentHorizontalAlignmentLeft;
    banner.contentEdgeInsets = UIEdgeInsetsMake(8, 14, 8, 14);
    [banner setTitle:[NSString stringWithFormat:@"%@\n%@", notice[@"peer"], notice[@"text"]] forState:UIControlStateNormal];
    [banner addTarget:self action:@selector(openCurrentNotice) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:banner];
    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [banner.topAnchor constraintEqualToAnchor:safe.topAnchor constant:5],
        [banner.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:10],
        [banner.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-10],
        [banner.heightAnchor constraintGreaterThanOrEqualToConstant:54]
    ]];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 4 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        if (self.noticeButton == banner) {
            [banner removeFromSuperview];
            self.noticeButton = nil;
        }
    });
}

- (void)openCurrentNotice {
    [self.noticeButton removeFromSuperview];
    self.noticeButton = nil;
    RetroHomeController *home = (RetroHomeController *)self.viewControllers.firstObject;
    [self popToRootViewControllerAnimated:NO];
    [home openNotice:self.currentNotice];
}
@end

UIViewController *CreateLinkViewController(void) {
    RetroHomeController *home = [[RetroHomeController alloc] init];
    UINavigationController *navigation = [[RetroNavigationController alloc] initWithRootViewController:home];
    navigation.navigationBar.barStyle = UIBarStyleBlack;
    navigation.navigationBar.barTintColor = Color(0x075E54);
    navigation.navigationBar.tintColor = [UIColor whiteColor];
    navigation.navigationBar.titleTextAttributes = @{NSForegroundColorAttributeName: [UIColor whiteColor]};
    navigation.navigationBar.translucent = NO;
    return navigation;
}
