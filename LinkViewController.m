#import <UIKit/UIKit.h>
#import <CoreImage/CoreImage.h>
#import <QuartzCore/QuartzCore.h>
#import <QuickLook/QuickLook.h>
#import <LocalAuthentication/LocalAuthentication.h>
#import <AVFoundation/AVFoundation.h>
#import <AVKit/AVKit.h>
#import <PDFKit/PDFKit.h>
#import <SafariServices/SafariServices.h>
#import <ImageIO/ImageIO.h>
#include <stdlib.h>
#include <string.h>
#include <math.h>
#include "qrengine.h"

static BOOL MakeGIFVideo(NSURL *input, NSURL *output) {
    NSNumber *inputSize = nil;
    if (![input getResourceValue:&inputSize forKey:NSURLFileSizeKey error:NULL] ||
        inputSize.unsignedLongLongValue > 20 * 1024 * 1024) return NO;
    CGImageSourceRef source = CGImageSourceCreateWithURL((__bridge CFURLRef)input, NULL);
    if (!source) return NO;
    BOOL success = NO;
    size_t count = CGImageSourceGetCount(source);
    if ([(__bridge NSString *)CGImageSourceGetType(source) isEqualToString:@"com.compuserve.gif"] && count > 0 && count <= 300) {
        NSDictionary *first = CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(source, 0, NULL));
        NSUInteger originalWidth = [first[(__bridge NSString *)kCGImagePropertyPixelWidth] unsignedIntegerValue];
        NSUInteger originalHeight = [first[(__bridge NSString *)kCGImagePropertyPixelHeight] unsignedIntegerValue];
        if (originalWidth && originalHeight && originalWidth <= 2048 && originalHeight <= 2048) {
            double scale = MIN(1.0, 480.0 / MAX(originalWidth, originalHeight));
            NSInteger width = MAX(2, ((NSInteger)(originalWidth * scale) / 2) * 2);
            NSInteger height = MAX(2, ((NSInteger)(originalHeight * scale) / 2) * 2);
            AVAssetWriter *writer = [[AVAssetWriter alloc] initWithURL:output fileType:AVFileTypeMPEG4 error:NULL];
            AVAssetWriterInput *track = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeVideo outputSettings:@{
                AVVideoCodecKey: AVVideoCodecTypeH264, AVVideoWidthKey: @(width), AVVideoHeightKey: @(height),
                AVVideoCompressionPropertiesKey: @{AVVideoAverageBitRateKey: @600000}
            }];
            if ([writer canAddInput:track]) {
                [writer addInput:track];
                AVAssetWriterInputPixelBufferAdaptor *adaptor =
                    [AVAssetWriterInputPixelBufferAdaptor assetWriterInputPixelBufferAdaptorWithAssetWriterInput:track
                        sourcePixelBufferAttributes:@{
                            (__bridge NSString *)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA),
                            (__bridge NSString *)kCVPixelBufferWidthKey: @(width), (__bridge NSString *)kCVPixelBufferHeightKey: @(height),
                            (__bridge NSString *)kCVPixelBufferCGBitmapContextCompatibilityKey: @YES
                        }];
                if ([writer startWriting]) {
                    [writer startSessionAtSourceTime:kCMTimeZero];
                    double seconds = 0;
                    NSTimeInterval deadline = [NSProcessInfo processInfo].systemUptime + 25;
                    CGColorSpaceRef colors = CGColorSpaceCreateDeviceRGB();
                    size_t index = 0;
                    for (; index < count; index++) {
                        @autoreleasepool {
                            while (!track.readyForMoreMediaData && writer.status == AVAssetWriterStatusWriting &&
                                   [NSProcessInfo processInfo].systemUptime < deadline) {
                                [NSThread sleepForTimeInterval:0.01];
                            }
                            if (!track.readyForMoreMediaData || [NSProcessInfo processInfo].systemUptime >= deadline ||
                                seconds >= 30 || !adaptor.pixelBufferPool) break;
                            NSDictionary *properties = CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(source, index, NULL));
                            NSUInteger frameWidth = [properties[(__bridge NSString *)kCGImagePropertyPixelWidth] unsignedIntegerValue];
                            NSUInteger frameHeight = [properties[(__bridge NSString *)kCGImagePropertyPixelHeight] unsignedIntegerValue];
                            if (frameWidth > 2048 || frameHeight > 2048) break;
                            NSDictionary *gif = properties[(__bridge NSString *)kCGImagePropertyGIFDictionary];
                            NSNumber *delay = gif[(__bridge NSString *)kCGImagePropertyGIFUnclampedDelayTime] ?:
                                gif[(__bridge NSString *)kCGImagePropertyGIFDelayTime];
                            double duration = delay.doubleValue >= 0.02 ? delay.doubleValue : 0.1;
                            CGImageRef frame = CGImageSourceCreateImageAtIndex(source, index,
                                (__bridge CFDictionaryRef)@{(__bridge NSString *)kCGImageSourceShouldCache: @NO});
                            if (!frame) break;
                            CVPixelBufferRef buffer = NULL;
                            if (CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, adaptor.pixelBufferPool, &buffer) != kCVReturnSuccess) {
                                CGImageRelease(frame);
                                break;
                            }
                            BOOL appended = NO;
                            if (CVPixelBufferLockBaseAddress(buffer, 0) == kCVReturnSuccess) {
                                CGContextRef canvas = CGBitmapContextCreate(CVPixelBufferGetBaseAddress(buffer), width, height, 8,
                                    CVPixelBufferGetBytesPerRow(buffer), colors, kCGBitmapByteOrder32Little | kCGImageAlphaPremultipliedFirst);
                                if (canvas) {
                                    CGRect bounds = CGRectMake(0, 0, width, height);
                                    CGContextSetRGBFillColor(canvas, 1, 1, 1, 1);
                                    CGContextFillRect(canvas, bounds);
                                    CGContextDrawImage(canvas, bounds, frame);
                                    CGContextRelease(canvas);
                                }
                                CVPixelBufferUnlockBaseAddress(buffer, 0);
                                if (canvas) appended = [adaptor appendPixelBuffer:buffer withPresentationTime:CMTimeMakeWithSeconds(seconds, 600)];
                            }
                            CVPixelBufferRelease(buffer);
                            CGImageRelease(frame);
                            if (!appended) break;
                            seconds += duration;
                        }
                    }
                    CGColorSpaceRelease(colors);
                    if (index == count && seconds <= 30) {
                        [writer endSessionAtSourceTime:CMTimeMakeWithSeconds(seconds, 600)];
                        [track markAsFinished];
                        dispatch_semaphore_t finished = dispatch_semaphore_create(0);
                        [writer finishWritingWithCompletionHandler:^{ dispatch_semaphore_signal(finished); }];
                        success = dispatch_semaphore_wait(finished, dispatch_time(DISPATCH_TIME_NOW, 15 * NSEC_PER_SEC)) == 0 &&
                            writer.status == AVAssetWriterStatusCompleted;
                    }
                    if (!success && writer.status == AVAssetWriterStatusWriting) [writer cancelWriting];
                }
            }
        }
    }
    CFRelease(source);
    return success;
}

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

static NSString *JSONString(id value) {
    NSData *encoded = [NSJSONSerialization dataWithJSONObject:value options:0 error:NULL];
    return encoded ? [[NSString alloc] initWithData:encoded encoding:NSUTF8StringEncoding] : nil;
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

@interface RetroGalleryController : UITableViewController
@property (nonatomic, copy) NSArray<NSArray *> *sections;
@property (nonatomic, copy) NSArray<NSString *> *headings;
@property (nonatomic, copy) void (^openAttachment)(NSDictionary *);
@property (nonatomic) BOOL mediaBrowser;
@property (nonatomic) NSInteger category;
@end

@implementation RetroGalleryController
- (void)viewDidLoad {
    [super viewDidLoad];
    if (!self.mediaBrowser) return;
    UISegmentedControl *tabs = [[UISegmentedControl alloc] initWithItems:self.headings];
    tabs.selectedSegmentIndex = 0;
    tabs.tintColor = Color(0x075E54);
    [tabs addTarget:self action:@selector(selectCategory:) forControlEvents:UIControlEventValueChanged];
    UIView *header = [[UIView alloc] initWithFrame:CGRectMake(0, 0, self.tableView.bounds.size.width, 54)];
    tabs.frame = CGRectInset(header.bounds, 12, 10);
    tabs.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    [header addSubview:tabs];
    self.tableView.tableHeaderView = header;
    [self selectCategory:tabs];
}
- (void)selectCategory:(UISegmentedControl *)tabs {
    self.category = tabs.selectedSegmentIndex;
    BOOL empty = self.sections[self.category].count == 0;
    if (empty) {
        UILabel *label = [[UILabel alloc] init];
        label.text = @[@"Nenhuma mídia", @"Nenhum link", @"Nenhum documento"][self.category];
        label.textAlignment = NSTextAlignmentCenter;
        label.textColor = Color(0x52615E);
        label.font = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
        self.tableView.backgroundView = label;
    } else {
        self.tableView.backgroundView = nil;
    }
    [self.tableView reloadData];
    [self.tableView setContentOffset:CGPointMake(0, -self.tableView.adjustedContentInset.top) animated:NO];
}
- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView { return self.mediaBrowser ? 1 : self.sections.count; }
- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    NSUInteger count = self.sections[self.mediaBrowser ? self.category : section].count;
    return self.mediaBrowser && self.category == 0 ? (count + 2) / 3 : count;
}
- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    return self.mediaBrowser ? nil : self.headings[section];
}
- (CGFloat)tableView:(UITableView *)tableView heightForRowAtIndexPath:(NSIndexPath *)indexPath {
    return self.mediaBrowser && self.category == 0 ? floor(tableView.bounds.size.width / 3) : 60;
}
- (void)openMediaTile:(UIButton *)button {
    NSArray *media = self.sections.firstObject;
    if (self.openAttachment && button.tag >= 0 && (NSUInteger)button.tag < media.count) {
        self.openAttachment(media[button.tag]);
    }
}
- (UITableViewCell *)mediaTilesForRow:(NSInteger)row {
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    UIStackView *tiles = [[UIStackView alloc] init];
    tiles.translatesAutoresizingMaskIntoConstraints = NO;
    tiles.spacing = 2;
    tiles.distribution = UIStackViewDistributionFillEqually;
    NSArray *media = self.sections.firstObject;
    for (NSInteger slot = 0; slot < 3; slot++) {
        NSInteger index = row * 3 + slot;
        if ((NSUInteger)index >= media.count) {
            [tiles addArrangedSubview:[[UIView alloc] init]];
            continue;
        }
        NSDictionary *entry = media[index];
        UIButton *tile = [UIButton buttonWithType:UIButtonTypeCustom];
        tile.tag = index;
        tile.clipsToBounds = YES;
        tile.backgroundColor = Color(0xDBECE5);
        tile.imageView.contentMode = UIViewContentModeScaleAspectFill;
        NSString *kind = entry[@"kind"];
        NSData *bytes = [entry[@"thumbnail"] length] ? [[NSData alloc] initWithBase64EncodedString:entry[@"thumbnail"] options:0] : nil;
        UIImage *thumbnail = bytes ? [UIImage imageWithData:bytes] : nil;
        if (thumbnail) {
            [tile setBackgroundImage:thumbnail forState:UIControlStateNormal];
            tile.contentMode = UIViewContentModeScaleAspectFill;
        }
        NSString *label = @{@"video": @"▶", @"gif": @"GIF", @"audio": @"♪", @"voice": @"♪",
                             @"image": @"Foto", @"sticker": @"Figurinha"}[kind] ?: @"Mídia";
        if (!thumbnail || [@[@"video", @"gif"] containsObject:kind]) {
            [tile setTitle:label forState:UIControlStateNormal];
            [tile setTitleColor:thumbnail ? [UIColor whiteColor] : Color(0x075E54) forState:UIControlStateNormal];
            tile.titleLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightSemibold];
        }
        tile.accessibilityLabel = [NSString stringWithFormat:@"%@ · %@", entry[@"text"] ?: label, MessageTime(entry[@"time"])];
        [tile addTarget:self action:@selector(openMediaTile:) forControlEvents:UIControlEventTouchUpInside];
        [tiles addArrangedSubview:tile];
    }
    [cell.contentView addSubview:tiles];
    [NSLayoutConstraint activateConstraints:@[
        [tiles.topAnchor constraintEqualToAnchor:cell.contentView.topAnchor],
        [tiles.bottomAnchor constraintEqualToAnchor:cell.contentView.bottomAnchor constant:-2],
        [tiles.leadingAnchor constraintEqualToAnchor:cell.contentView.leadingAnchor],
        [tiles.trailingAnchor constraintEqualToAnchor:cell.contentView.trailingAnchor]
    ]];
    return cell;
}
- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    if (self.mediaBrowser && self.category == 0) return [self mediaTilesForRow:indexPath.row];
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"gallery"];
    if (!cell) cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"gallery"];
    NSDictionary *entry = self.sections[self.mediaBrowser ? self.category : indexPath.section][indexPath.row];
    cell.textLabel.text = [entry[@"filename"] length] ? entry[@"filename"] : entry[@"text"];
    cell.detailTextLabel.text = entry[@"subtitle"] ?: (entry[@"time"] ? MessageTime(entry[@"time"]) : nil);
    if (self.mediaBrowser && self.category == 1) {
        NSURL *url = entry[@"url"];
        cell.textLabel.text = url.host ?: entry[@"text"];
        cell.detailTextLabel.text = url.absoluteString;
        cell.imageView.image = MenuIcon(1);
    } else if (self.mediaBrowser) {
        NSString *extension = [entry[@"filename"] pathExtension].uppercaseString;
        if (extension.length) cell.detailTextLabel.text = [NSString stringWithFormat:@"%@ · %@", extension, cell.detailTextLabel.text];
        cell.imageView.image = MenuIcon(1);
    }
    cell.accessoryType = self.openAttachment || entry[@"url"] ? UITableViewCellAccessoryDisclosureIndicator : UITableViewCellAccessoryNone;
    return cell;
}
- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (self.mediaBrowser && self.category == 0) return;
    NSDictionary *entry = self.sections[self.mediaBrowser ? self.category : indexPath.section][indexPath.row];
    NSURL *url = entry[@"url"];
    if (url) {
        SFSafariViewController *browser = [[SFSafariViewController alloc] initWithURL:url];
        [self presentViewController:browser animated:YES completion:nil];
    }
    else if (self.openAttachment) self.openAttachment(entry);
}
@end

@interface RetroTimedPreview : UIViewController
@property (nonatomic, strong) NSURL *file;
@property (nonatomic, copy) NSString *kind;
@property (nonatomic) NSTimeInterval deadline;
@property (nonatomic, strong) NSTimer *expiryTimer;
@property (nonatomic, strong) AVPlayerViewController *video;
@property (nonatomic, copy) void (^cleanup)(void);
@end

@implementation RetroTimedPreview
- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor blackColor];
    self.title = @"Anexo temporário";
    self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemDone
        target:self action:@selector(close)];
    NSTimeInterval remaining = self.deadline - NSDate.date.timeIntervalSince1970;
    if (remaining <= 0) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self close]; });
        return;
    }
    self.expiryTimer = [NSTimer timerWithTimeInterval:remaining target:self selector:@selector(close)
        userInfo:nil repeats:NO];
    [[NSRunLoop mainRunLoop] addTimer:self.expiryTimer forMode:NSRunLoopCommonModes];
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(close)
        name:UIApplicationDidEnterBackgroundNotification object:nil];
    UIView *content = nil;
    if ([@[@"image", @"sticker"] containsObject:self.kind]) {
        UIImageView *image = [[UIImageView alloc] initWithImage:[UIImage imageWithContentsOfFile:self.file.path]];
        image.contentMode = UIViewContentModeScaleAspectFit;
        if (image.image) content = image;
    } else if ([@[@"video", @"gif"] containsObject:self.kind]) {
        self.video = [[AVPlayerViewController alloc] init];
        self.video.allowsPictureInPicturePlayback = NO;
        self.video.player = [AVPlayer playerWithURL:self.file];
        self.video.player.allowsExternalPlayback = NO;
        [self addChildViewController:self.video];
        content = self.video.view;
    } else if ([self.file.pathExtension.lowercaseString isEqualToString:@"pdf"]) {
        PDFView *pdf = [[PDFView alloc] init];
        pdf.document = [[PDFDocument alloc] initWithURL:self.file];
        pdf.autoScales = YES;
        if (pdf.document) content = pdf;
    }
    if (!content) {
        UILabel *label = [[UILabel alloc] init];
        label.text = @"Prévia indisponível para este formato.";
        label.textAlignment = NSTextAlignmentCenter;
        label.textColor = UIColor.whiteColor;
        label.numberOfLines = 0;
        content = label;
    }
    content.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:content];
    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [content.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor],
        [content.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor],
        [content.topAnchor constraintEqualToAnchor:safe.topAnchor],
        [content.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor]
    ]];
    [self.video didMoveToParentViewController:self];
}
- (void)close {
    [self.expiryTimer invalidate];
    self.expiryTimer = nil;
    [self.video.player pause];
    [self.video.player replaceCurrentItemWithPlayerItem:nil];
    if (self.cleanup) self.cleanup();
    self.cleanup = nil;
    [self dismissViewControllerAnimated:YES completion:nil];
}
- (void)viewDidDisappear:(BOOL)animated {
    [super viewDidDisappear:animated];
    if (self.navigationController.isBeingDismissed) [self close];
}
- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}
@end

@interface RetroChatController : UIViewController <UITableViewDataSource, UITableViewDelegate,
    UIDocumentPickerDelegate, QLPreviewControllerDataSource, QLPreviewControllerDelegate,
    UIImagePickerControllerDelegate, UINavigationControllerDelegate, AVAudioRecorderDelegate, AVAudioPlayerDelegate>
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
@property (nonatomic, copy) NSDictionary *replyTarget;
@property (nonatomic, strong) UIButton *replyPreview;
@property (nonatomic) BOOL protectedChat;
@property (nonatomic, strong) UIButton *microphone;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSString *> *mentions;
#define RETRO_CAPTURE_PROPERTIES
#include "RetroCapture.inc"
#undef RETRO_CAPTURE_PROPERTIES
@end

@implementation RetroChatController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.historyLimit = 60;
    self.olderButton = [[UIBarButtonItem alloc] initWithTitle:@"Mais antigas"
        style:UIBarButtonItemStylePlain target:self action:@selector(loadOlder)];
    UIBarButtonItem *search = [[UIBarButtonItem alloc] initWithTitle:@"Detalhes" style:UIBarButtonItemStylePlain
        target:self action:@selector(conversationDetails)];
    search.accessibilityLabel = @"Opções da conversa";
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
    self.microphone = [UIButton buttonWithType:UIButtonTypeSystem];
    self.microphone.accessibilityLabel = @"Gravar mensagem de voz";
    [self.microphone setTitle:@"🎙" forState:UIControlStateNormal];
    [self.microphone addTarget:self action:@selector(recordVoiceMessage) forControlEvents:UIControlEventTouchUpInside];
    [self.microphone setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];

    self.attach = [UIButton buttonWithType:UIButtonTypeSystem];
    [self.attach setImage:MenuIcon(1) forState:UIControlStateNormal];
    self.attach.accessibilityLabel = @"Anexar arquivo";
    [self.attach addTarget:self action:@selector(chooseAttachment) forControlEvents:UIControlEventTouchUpInside];
    [self.table addGestureRecognizer:[[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(messageMenu:)]];
    NSMutableArray *controls = [NSMutableArray arrayWithObjects:self.attach, self.draft, self.send, self.microphone, nil];
    if ([self.chat hasSuffix:@"@g.us"]) {
        UIButton *mention = [UIButton buttonWithType:UIButtonTypeSystem];
        [mention setTitle:@"@" forState:UIControlStateNormal];
        mention.accessibilityLabel = @"Mencionar participante";
        [mention addTarget:self action:@selector(chooseMention) forControlEvents:UIControlEventTouchUpInside];
        [mention setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
        [controls insertObject:mention atIndex:1];
    }
    UIStackView *input = [[UIStackView alloc] initWithArrangedSubviews:controls];
    [self.draft addTarget:self action:@selector(updateComposerButtons) forControlEvents:UIControlEventEditingChanged];
    [self updateComposerButtons];
    input.spacing = 10;
    self.replyPreview = [UIButton buttonWithType:UIButtonTypeSystem];
    self.replyPreview.hidden = YES;
    self.replyPreview.contentHorizontalAlignment = UIControlContentHorizontalAlignmentLeft;
    self.replyPreview.titleLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    [self.replyPreview addTarget:self action:@selector(clearReply) forControlEvents:UIControlEventTouchUpInside];
    UIStackView *composer = [[UIStackView alloc] initWithArrangedSubviews:@[self.replyPreview, input]];
    composer.axis = UILayoutConstraintAxisVertical;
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
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(stopCaptureAndPlayback)
        name:UIApplicationDidEnterBackgroundNotification object:nil];
    if (self.protectedChat) {
        [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(closeProtectedChat)
            name:UIApplicationDidEnterBackgroundNotification object:nil];
    }
}

- (void)closeProtectedChat {
    UINavigationController *navigation = self.navigationController;
    [navigation dismissViewControllerAnimated:NO completion:nil];
    [navigation popToRootViewControllerAnimated:NO];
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
    if (self.isMovingFromParentViewController) [self stopCaptureAndPlayback];
    [self.view endEditing:YES];
}

- (void)updateComposerButtons {
    BOOL hasText = [[self.draft.text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet] length] > 0;
    self.send.hidden = !hasText;
    self.microphone.hidden = hasText;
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
    self.microphone.enabled = !self.sending && connected;
    [self updateComposerButtons];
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
        NSArray<NSString *> *typing = DecodeJSON(ReadLinkChatTyping((char *)path.fileSystemRepresentation, (char *)chat.UTF8String));
        if (anchor.length) {
            NSArray *context = DecodeJSON(ReadLinkHistoryAround((char *)path.fileSystemRepresentation,
                (char *)chat.UTF8String, (char *)anchor.UTF8String));
            history = context ? @{@"messages": context, @"more": @NO} : nil;
        } else {
            history = DecodeJSON(ReadLinkHistory((char *)path.fileSystemRepresentation, (char *)chat.UTF8String, limit));
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            self.readingHistory = NO;
            UILabel *presence = (UILabel *)self.navigationItem.titleView;
            if (typing.count > 0) {
                if (!presence) presence = [[UILabel alloc] init];
                presence.text = typing.count == 1 ? [NSString stringWithFormat:@"%@ digitando…", typing.firstObject] :
                    [NSString stringWithFormat:@"%lu pessoas digitando…", (unsigned long)typing.count];
                presence.textColor = Color(0x075E54);
                presence.font = [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
                [presence sizeToFit];
                self.navigationItem.titleView = presence;
            } else if (presence) {
                self.navigationItem.titleView = nil;
            }
            if (!history || limit != self.historyLimit || ![anchor isEqualToString:self.historyAnchor ?: @""]) return;
            self.moreLocal = [history[@"more"] boolValue];
            NSArray *loaded = history[@"messages"];
            NSDictionary *last = loaded.lastObject;
            NSString *messageID = last[@"id"] ?: @"";
            if (![self.lastReadID isEqualToString:messageID] &&
                self.view.window && !self.presentedViewController &&
                [UIApplication sharedApplication].applicationState == UIApplicationStateActive) {
                self.lastReadID = messageID;
                long long until = last ? [last[@"time"] longLongValue] : 1;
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
                            @"image-once": @[@"public.jpeg", @"public.png"],
                            @"sticker": @[@"public.data"], @"audio": @[@"public.data"],
                            @"video": @[@"public.mpeg-4"], @"gif": @[@"com.compuserve.gif"]};
    NSArray *options = @[@[@"Imagem JPG ou PNG", @"image"], @[@"Imagem de visualização única", @"image-once"],
                         @[@"Documento", @"document"],
                         @[@"Figurinha WebP estática", @"sticker"], @[@"Áudio", @"audio"],
                         @[@"Vídeo MP4", @"video"], @[@"GIF", @"gif"]];
    __weak typeof(self) weakSelf = self;
    [self addCaptureActions:choices];
    for (NSArray *option in options) {
        [choices addAction:[UIAlertAction actionWithTitle:option[0] style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
            RetroChatController *controller = weakSelf;
            if (!controller) return;
            controller.attachmentKind = option[1];
            UIDocumentPickerMode mode = [option[1] isEqualToString:@"image-once"] ?
                UIDocumentPickerModeOpen : UIDocumentPickerModeImport;
            UIDocumentPickerViewController *picker = [[UIDocumentPickerViewController alloc]
                initWithDocumentTypes:types[option[1]] inMode:mode];
            picker.delegate = controller;
            [controller presentViewController:picker animated:YES completion:nil];
        }]];
    }
    [choices addAction:[UIAlertAction actionWithTitle:@"Localização" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        [weakSelf chooseCoordinates];
    }]];
    [choices addAction:[UIAlertAction actionWithTitle:@"Cancelar" style:UIAlertActionStyleCancel handler:nil]];
    choices.popoverPresentationController.sourceView = self.attach;
    choices.popoverPresentationController.sourceRect = self.attach.bounds;
    [self presentViewController:choices animated:YES completion:nil];
}

- (void)chooseCoordinates {
    UIAlertController *prompt = [UIAlertController alertControllerWithTitle:@"Enviar localização"
        message:@"Digite as coordenadas do local que deseja enviar." preferredStyle:UIAlertControllerStyleAlert];
    for (NSString *placeholder in @[@"Latitude", @"Longitude"]) {
        [prompt addTextFieldWithConfigurationHandler:^(UITextField *field) {
            field.placeholder = placeholder;
            field.keyboardType = UIKeyboardTypeNumbersAndPunctuation;
            field.autocorrectionType = UITextAutocorrectionTypeNo;
        }];
    }
    [prompt addAction:[UIAlertAction actionWithTitle:@"Cancelar" style:UIAlertActionStyleCancel handler:nil]];
    __weak typeof(self) weakSelf = self;
    __weak UIAlertController *weakPrompt = prompt;
    [prompt addAction:[UIAlertAction actionWithTitle:@"Enviar" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        NSArray<UITextField *> *fields = weakPrompt.textFields;
        NSString *latitude = [fields.firstObject.text stringByReplacingOccurrencesOfString:@"," withString:@"."];
        NSString *longitude = [fields.lastObject.text stringByReplacingOccurrencesOfString:@"," withString:@"."];
        if (!latitude || !longitude) return;
        [weakSelf sendAttachmentFile:nil coordinates:[NSString stringWithFormat:@"%@,%@", latitude, longitude] kind:@"location"];
    }]];
    [self presentViewController:prompt animated:YES completion:nil];
}

- (void)documentPicker:(UIDocumentPickerViewController *)controller didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    NSURL *file = urls.firstObject;
    NSString *kind = self.attachmentKind;
    self.attachmentKind = nil;
    if (!file || !kind) return;
    if ([kind isEqualToString:@"image-once"]) {
        UIAlertController *confirm = [UIAlertController alertControllerWithTitle:@"Enviar imagem de visualização única?"
            message:@"A imagem será enviada como mídia de visualização única." preferredStyle:UIAlertControllerStyleAlert];
        [confirm addAction:[UIAlertAction actionWithTitle:@"Cancelar" style:UIAlertActionStyleCancel handler:nil]];
        [confirm addAction:[UIAlertAction actionWithTitle:@"Enviar" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
            [self sendAttachmentFile:file coordinates:nil kind:kind];
        }]];
        [self presentViewController:confirm animated:YES completion:nil];
        return;
    }
    [self sendAttachmentFile:file coordinates:nil kind:kind];
}

- (void)sendAttachmentFile:(NSURL *)file coordinates:(NSString *)coordinates kind:(NSString *)kind {
    BOOL captured = [file.lastPathComponent hasPrefix:@"retrozap-capture-"] &&
        [file.URLByDeletingLastPathComponent.path.stringByStandardizingPath
            isEqualToString:[NSTemporaryDirectory() stringByStandardizingPath]];
    if (self.sending) {
        if (captured) [[NSFileManager defaultManager] removeItemAtURL:file error:NULL];
        return;
    }
    self.sending = YES;
    self.send.enabled = NO;
    self.attach.enabled = NO;
    self.navigationItem.prompt = @"Enviando anexo…";
    NSString *path = self.accountPath;
    NSString *chat = self.chat;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        BOOL access = [file startAccessingSecurityScopedResource];
        NSURL *prepared = file;
        NSURL *temporary = nil;
        NSString *error = nil;
        if ([kind isEqualToString:@"gif"]) {
            temporary = [[NSURL fileURLWithPath:NSTemporaryDirectory() isDirectory:YES]
                URLByAppendingPathComponent:[[NSUUID UUID].UUIDString stringByAppendingPathExtension:@"mp4"]];
            if (MakeGIFVideo(file, temporary)) {
                prepared = temporary;
            } else {
                error = @"Escolha um GIF de até 20 MB, 2.048 pixels por lado, 300 quadros e 30 segundos.";
            }
        }
        if (!error) {
            NSString *(^send)(const char *) = ^NSString *(const char *value) {
                char *raw = SendLinkAttachment((char *)path.fileSystemRepresentation, (char *)chat.UTF8String,
                                               (char *)value, (char *)kind.UTF8String);
                NSString *message = raw ? [NSString stringWithUTF8String:raw] : nil;
                free(raw);
                return message;
            };
            if ([kind isEqualToString:@"image-once"]) {
                NSFileCoordinator *coordinator = [[NSFileCoordinator alloc] initWithFilePresenter:nil];
                __block NSString *sendError;
                NSError *fileError = nil;
                [coordinator coordinateReadingItemAtURL:prepared options:0 error:&fileError
                    byAccessor:^(NSURL *readable) { sendError = send(readable.fileSystemRepresentation); }];
                error = fileError ? @"Não foi possível abrir a imagem selecionada." : sendError;
            } else {
                error = send(coordinates ? coordinates.UTF8String : prepared.fileSystemRepresentation);
            }
        }
        if (temporary) [[NSFileManager defaultManager] removeItemAtURL:temporary error:NULL];
        if (access) [file stopAccessingSecurityScopedResource];
        if (captured) [[NSFileManager defaultManager] removeItemAtURL:file error:NULL];
        dispatch_async(dispatch_get_main_queue(), ^{
            self.sending = NO;
            self.navigationItem.prompt = nil;
            if (error) [self notice:error];
            else if ([kind isEqualToString:@"image-once"]) [self notice:@"Imagem de visualização única enviada."];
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
    [self openAttachmentEntry:self.messages[indexPath.row] presenter:self];
}

- (void)openAttachmentEntry:(NSDictionary *)entry presenter:(UIViewController *)presenter {
    NSString *kind = entry[@"kind"];
    if (![kind length] || self.downloading) return;
    NSTimeInterval deadline = [entry[@"expiresAt"] doubleValue];
    if (deadline > 0 && deadline <= NSDate.date.timeIntervalSince1970) {
        [self notice:@"Este anexo expirou."];
        return;
    }
    if ([self isPlayableAudioEntry:entry]) {
        [self toggleAudioEntry:entry presenter:presenter];
        return;
    }
    if ([kind isEqualToString:@"location"]) {
        NSArray<NSString *> *lines = [entry[@"text"] componentsSeparatedByString:@"\n"];
        if (lines.count < 2) return;
        NSString *coordinates = [lines[1] stringByReplacingOccurrencesOfString:@" " withString:@""];
        NSURLComponents *map = [NSURLComponents componentsWithString:@"maps://"];
        map.queryItems = @[[NSURLQueryItem queryItemWithName:@"ll" value:coordinates],
                           [NSURLQueryItem queryItemWithName:@"q" value:@"Localização"]];
        NSURL *url = map.URL;
        if (url) [[UIApplication sharedApplication] openURL:url options:@{} completionHandler:^(BOOL opened) {
            if (!opened) [self notice:entry[@"text"]];
        }];
        return;
    }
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
            if (!presenter.view.window || presenter.presentedViewController) { [self discardPreview]; return; }
            if (deadline > 0) {
                if (deadline <= NSDate.date.timeIntervalSince1970) { [self discardPreview]; return; }
                RetroTimedPreview *viewer = [[RetroTimedPreview alloc] init];
                viewer.file = preview;
                viewer.kind = kind;
                viewer.deadline = deadline;
                __weak typeof(self) weakSelf = self;
                viewer.cleanup = ^{ [weakSelf discardPreview]; };
                UINavigationController *navigation = [[UINavigationController alloc] initWithRootViewController:viewer];
                navigation.modalPresentationStyle = UIModalPresentationFullScreen;
                [presenter presentViewController:navigation animated:YES completion:nil];
            } else if ([QLPreviewController canPreviewItem:preview]) {
                QLPreviewController *viewer = [[QLPreviewController alloc] init];
                viewer.dataSource = self;
                viewer.delegate = self;
                [presenter presentViewController:viewer animated:YES completion:nil];
            } else {
                UIActivityViewController *share = [[UIActivityViewController alloc] initWithActivityItems:@[preview] applicationActivities:nil];
                share.popoverPresentationController.sourceView = presenter.view;
                share.popoverPresentationController.sourceRect = CGRectMake(CGRectGetMidX(presenter.view.bounds), CGRectGetMidY(presenter.view.bounds), 1, 1);
                __weak typeof(self) weakSelf = self;
                share.completionWithItemsHandler = ^(UIActivityType type, BOOL completed, NSArray *items, NSError *error) {
                    [weakSelf discardPreview];
                };
                [presenter presentViewController:share animated:YES completion:nil];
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

- (void)conversationDetails {
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:self.title message:nil preferredStyle:UIAlertControllerStyleActionSheet];
    [sheet addAction:[UIAlertAction actionWithTitle:@"Mídia, links e documentos" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        [self openGallery];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"Fixadas e favoritas" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        [self openMarkedMessages];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"Buscar na conversa" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        [self searchConversation];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"Mensagens temporárias" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        [self chooseExpiry];
    }]];
    if ([self.chat hasSuffix:@"@g.us"]) {
        [sheet addAction:[UIAlertAction actionWithTitle:@"Participantes" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
            [self openGroupMembersForMention:NO];
        }]];
        [sheet addAction:[UIAlertAction actionWithTitle:@"Convidar por link" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
            [self showGroupInvite];
        }]];
    }
    if (![self.chat hasSuffix:@"@g.us"]) {
        [sheet addAction:[UIAlertAction actionWithTitle:@"Bloquear contato" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *action) {
            [self confirmContactBlock];
        }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:@"Cancelar" style:UIAlertActionStyleCancel handler:nil]];
    sheet.popoverPresentationController.barButtonItem = self.navigationItem.rightBarButtonItems.firstObject;
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)openGroupMembersForMention:(BOOL)mention {
    NSString *path = self.accountPath, *group = self.chat;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSDictionary *result = DecodeJSON(ReadLinkGroupParticipants((char *)path.fileSystemRepresentation, (char *)group.UTF8String));
        dispatch_async(dispatch_get_main_queue(), ^{
            if (self.navigationController.topViewController != self) return;
            if (!result || result[@"error"]) {
                [self notice:result[@"error"] ?: @"Não foi possível consultar os participantes."];
                return;
            }
            NSMutableArray *rows = [NSMutableArray array];
            for (NSDictionary *participant in result[@"participants"]) {
                if (mention && [participant[@"self"] boolValue]) continue;
                NSMutableDictionary *row = [participant mutableCopy];
                row[@"text"] = participant[@"name"];
                row[@"subtitle"] = [participant[@"admin"] boolValue] ? @"Administrador" : @"Participante";
                [rows addObject:row];
            }
            RetroGalleryController *list = [[RetroGalleryController alloc] initWithStyle:UITableViewStyleGrouped];
            list.title = mention ? @"Mencionar" : @"Participantes";
            list.sections = @[rows];
            list.headings = @[@"Participantes"];
            __weak typeof(self) weakSelf = self;
            __weak RetroGalleryController *weakList = list;
            list.openAttachment = ^(NSDictionary *member) {
                if ([member[@"self"] boolValue]) return;
                if (mention) {
                    [weakSelf insertMention:member];
                    [weakSelf.navigationController popViewControllerAnimated:YES];
                    return;
                }
                [weakSelf groupMemberActions:member presenter:weakList];
            };
            if (!mention) {
                list.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemAdd
                    target:self action:@selector(askGroupMemberNumber)];
            }
            [self.navigationController pushViewController:list animated:YES];
        });
    });
}

- (void)chooseMention {
    if (self.replyTarget) {
        [self notice:@"Envie a menção em uma nova mensagem."];
        return;
    }
    [self openGroupMembersForMention:YES];
}

- (void)insertMention:(NSDictionary *)member {
    NSString *jid = member[@"jid"];
    NSString *user = [jid componentsSeparatedByString:@"@"].firstObject;
    if (!user.length) return;
    if (!self.mentions) self.mentions = [NSMutableDictionary dictionary];
    NSString *token = [@"@" stringByAppendingString:user];
    self.mentions[token] = jid;
    NSString *draft = self.draft.text ?: @"";
    if ([draft hasSuffix:@"@"]) draft = [draft substringToIndex:draft.length - 1];
    self.draft.text = [NSString stringWithFormat:@"%@%@%@ ", draft,
        draft.length && ![draft hasSuffix:@" "] ? @" " : @"", token];
    [self updateComposerButtons];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 450 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        if (self.navigationController.topViewController == self) [self.draft becomeFirstResponder];
    });
}

- (void)askGroupMemberNumber {
    UIViewController *presenter = self.navigationController.topViewController;
    UIAlertController *prompt = [UIAlertController alertControllerWithTitle:@"Adicionar participante"
        message:@"Informe o número com código do país e DDD." preferredStyle:UIAlertControllerStyleAlert];
    [prompt addTextFieldWithConfigurationHandler:^(UITextField *field) {
        field.keyboardType = UIKeyboardTypePhonePad;
        field.placeholder = @"+55 11 99999-0000";
    }];
    [prompt addAction:[UIAlertAction actionWithTitle:@"Cancelar" style:UIAlertActionStyleCancel handler:nil]];
    __weak UIAlertController *weakPrompt = prompt;
    [prompt addAction:[UIAlertAction actionWithTitle:@"Adicionar" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        NSString *number = weakPrompt.textFields.firstObject.text ?: @"";
        char *raw = NormalizeLinkRecipient((char *)number.UTF8String);
        NSString *jid = raw ? [NSString stringWithUTF8String:raw] : nil;
        free(raw);
        if (jid) [self changeGroupMember:jid action:@"add" presenter:presenter];
        else [self showGroupResult:@"Inclua o código do país e o DDD." presenter:presenter];
    }]];
    [presenter presentViewController:prompt animated:YES completion:nil];
}

- (void)groupMemberActions:(NSDictionary *)member presenter:(UIViewController *)presenter {
    BOOL admin = [member[@"admin"] boolValue];
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:member[@"name"]
        message:nil preferredStyle:UIAlertControllerStyleActionSheet];
    [sheet addAction:[UIAlertAction actionWithTitle:admin ? @"Dispensar como administrador" : @"Tornar administrador"
        style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
            [self changeGroupMember:member[@"jid"] action:admin ? @"demote" : @"promote" presenter:presenter];
        }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"Remover do grupo" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *action) {
        UIAlertController *confirm = [UIAlertController alertControllerWithTitle:@"Remover participante?"
            message:member[@"name"] preferredStyle:UIAlertControllerStyleAlert];
        [confirm addAction:[UIAlertAction actionWithTitle:@"Cancelar" style:UIAlertActionStyleCancel handler:nil]];
        [confirm addAction:[UIAlertAction actionWithTitle:@"Remover" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *item) {
            [self changeGroupMember:member[@"jid"] action:@"remove" presenter:presenter];
        }]];
        [presenter presentViewController:confirm animated:YES completion:nil];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"Cancelar" style:UIAlertActionStyleCancel handler:nil]];
    sheet.popoverPresentationController.sourceView = presenter.view;
    sheet.popoverPresentationController.sourceRect = CGRectMake(CGRectGetMidX(presenter.view.bounds), CGRectGetMidY(presenter.view.bounds), 1, 1);
    [presenter presentViewController:sheet animated:YES completion:nil];
}

- (void)showGroupResult:(NSString *)message presenter:(UIViewController *)presenter {
    if (self.navigationController.topViewController != presenter) return;
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"RetroZap" message:message preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
    [presenter presentViewController:alert animated:YES completion:nil];
}

- (void)changeGroupMember:(NSString *)jid action:(NSString *)action presenter:(UIViewController *)presenter {
    NSString *path = self.accountPath, *group = self.chat;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSDictionary *result = DecodeJSON(UpdateLinkGroupParticipant((char *)path.fileSystemRepresentation, (char *)group.UTF8String,
            (char *)jid.UTF8String, (char *)action.UTF8String));
        dispatch_async(dispatch_get_main_queue(), ^{
            if (self.navigationController.topViewController != presenter) return;
            if (!result || result[@"error"]) {
                [self showGroupResult:result[@"error"] ?: @"Não foi possível alterar o participante." presenter:presenter];
                return;
            }
            [self.navigationController popViewControllerAnimated:NO];
            [self openGroupMembersForMention:NO];
        });
    });
}

- (void)showGroupInvite {
    NSString *path = self.accountPath, *group = self.chat;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSDictionary *result = DecodeJSON(ReadLinkGroupInvite((char *)path.fileSystemRepresentation, (char *)group.UTF8String));
        dispatch_async(dispatch_get_main_queue(), ^{
            if (self.navigationController.topViewController != self) return;
            NSString *link = result[@"link"];
            if (!link.length) { [self notice:result[@"error"] ?: @"Não foi possível obter o convite."]; return; }
            UIActivityViewController *share = [[UIActivityViewController alloc] initWithActivityItems:@[link] applicationActivities:nil];
            share.popoverPresentationController.barButtonItem = self.navigationItem.rightBarButtonItems.firstObject;
            [self presentViewController:share animated:YES completion:nil];
        });
    });
}

- (void)openGroupReceipts:(NSDictionary *)entry {
    NSString *path = self.accountPath, *group = self.chat, *identifier = entry[@"id"];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSDictionary *result = DecodeJSON(ReadLinkGroupReceipts((char *)path.fileSystemRepresentation, (char *)group.UTF8String,
            (char *)identifier.UTF8String));
        dispatch_async(dispatch_get_main_queue(), ^{
            if (self.navigationController.topViewController != self) return;
            if (!result || result[@"error"]) { [self notice:result[@"error"] ?: @"Não foi possível consultar os recibos."]; return; }
            NSMutableArray *read = [NSMutableArray array], *delivered = [NSMutableArray array];
            for (NSDictionary *receipt in result[@"receipts"]) {
                NSMutableArray *section = [receipt[@"level"] intValue] == 5 ? read : delivered;
                [section addObject:@{@"text": receipt[@"name"]}];
            }
            if (!read.count && !delivered.count) { [self notice:@"Nenhuma confirmação recebida para esta mensagem."]; return; }
            RetroGalleryController *info = [[RetroGalleryController alloc] initWithStyle:UITableViewStyleGrouped];
            info.title = @"Dados da mensagem";
            info.sections = @[read, delivered];
            info.headings = @[@"Lida por", @"Entregue a"];
            [self.navigationController pushViewController:info animated:YES];
        });
    });
}

- (void)chooseExpiry {
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:@"Mensagens temporárias"
        message:@"O prazo vale para novos textos enviados nesta conversa." preferredStyle:UIAlertControllerStyleActionSheet];
    NSArray *options = @[@[@"24 horas", @86400], @[@"7 dias", @604800], @[@"90 dias", @7776000], @[@"Desativar", @0]];
    for (NSArray *option in options) {
        [sheet addAction:[UIAlertAction actionWithTitle:option[0] style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
            NSString *path = self.accountPath, *chat = self.chat;
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                int seconds = [option[1] intValue];
                char *raw = SetLinkChatExpiry((char *)path.fileSystemRepresentation, (char *)chat.UTF8String, seconds);
                NSString *message = raw ? [NSString stringWithUTF8String:raw] :
                    (seconds ? [NSString stringWithFormat:@"Prazo de %@ ativado.", option[0]] : @"Prazo desativado.");
                free(raw);
                dispatch_async(dispatch_get_main_queue(), ^{ if (self.view.window) [self notice:message]; });
            });
        }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:@"Cancelar" style:UIAlertActionStyleCancel handler:nil]];
    sheet.popoverPresentationController.barButtonItem = self.navigationItem.rightBarButtonItems.firstObject;
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)confirmContactBlock {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Bloquear contato?"
        message:@"O bloqueio será aplicado à conta vinculada." preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"Cancelar" style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"Bloquear" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *action) {
        NSString *path = self.accountPath, *chat = self.chat;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            char *raw = SetLinkContactBlocked((char *)path.fileSystemRepresentation, (char *)chat.UTF8String, 1);
            NSString *message = raw ? [NSString stringWithUTF8String:raw] : @"Contato bloqueado.";
            free(raw);
            dispatch_async(dispatch_get_main_queue(), ^{ if (self.view.window) [self notice:message]; });
        });
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)openGallery {
    NSString *path = self.accountPath, *chat = self.chat;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSArray *media = DecodeJSON(ReadLinkGallery((char *)path.fileSystemRepresentation, (char *)chat.UTF8String, "media"));
        NSArray *documents = DecodeJSON(ReadLinkGallery((char *)path.fileSystemRepresentation, (char *)chat.UTF8String, "documents"));
        NSArray *items = DecodeJSON(ReadLinkGallery((char *)path.fileSystemRepresentation, (char *)chat.UTF8String, "links"));
        NSMutableArray *links = [NSMutableArray array];
        NSDataDetector *detector = [NSDataDetector dataDetectorWithTypes:NSTextCheckingTypeLink error:NULL];
        for (NSDictionary *entry in items) {
            NSString *body = entry[@"text"];
            [detector enumerateMatchesInString:body options:0 range:NSMakeRange(0, body.length)
                usingBlock:^(NSTextCheckingResult *match, NSMatchingFlags flags, BOOL *stop) {
                    NSString *scheme = match.URL.scheme.lowercaseString;
                    if ([scheme isEqualToString:@"https"] || [scheme isEqualToString:@"http"]) {
                        [links addObject:@{@"url": match.URL, @"text": match.URL.absoluteString, @"time": entry[@"time"]}];
                    }
                }];
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            if (self.navigationController.topViewController != self) return;
            if (!items || !media || !documents) { [self notice:@"Não foi possível consultar a galeria."]; return; }
            RetroGalleryController *gallery = [[RetroGalleryController alloc] initWithStyle:UITableViewStyleGrouped];
            gallery.title = @"Mídia, links e documentos";
            gallery.headings = @[@"Mídia", @"Links", @"Documentos"];
            gallery.sections = @[media, links, documents];
            gallery.mediaBrowser = YES;
            __weak RetroGalleryController *viewer = gallery;
            __weak typeof(self) weakSelf = self;
            gallery.openAttachment = ^(NSDictionary *entry) {
                [weakSelf openAttachmentEntry:entry presenter:viewer];
            };
            [self.navigationController pushViewController:gallery animated:YES];
        });
    });
}

- (void)openMarkedMessages {
    NSString *path = self.accountPath, *chat = self.chat;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSArray *items = DecodeJSON(ReadLinkMarkedMessages((char *)path.fileSystemRepresentation, (char *)chat.UTF8String));
        NSMutableArray *pinned = [NSMutableArray array], *starred = [NSMutableArray array];
        for (NSDictionary *entry in items) {
            if ([entry[@"pinned"] boolValue]) [pinned addObject:entry];
            if ([entry[@"starred"] boolValue]) [starred addObject:entry];
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            if (self.navigationController.topViewController != self) return;
            if (!items) { [self notice:@"Não foi possível consultar as mensagens."]; return; }
            RetroGalleryController *list = [[RetroGalleryController alloc] initWithStyle:UITableViewStyleGrouped];
            list.title = @"Fixadas e favoritas";
            list.headings = @[@"Fixadas", @"Favoritas"];
            list.sections = @[pinned, starred];
            __weak typeof(self) weakSelf = self;
            list.openAttachment = ^(NSDictionary *entry) {
                weakSelf.historyAnchor = entry[@"id"];
                [weakSelf.navigationController popViewControllerAnimated:YES];
            };
            [self.navigationController pushViewController:list animated:YES];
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
    NSDictionary *reply = self.replyTarget;
    NSMutableOrderedSet *addresses = [NSMutableOrderedSet orderedSet];
    for (NSString *token in self.mentions) {
        NSString *escaped = [NSRegularExpression escapedPatternForString:token];
        NSString *pattern = [NSString stringWithFormat:@"(?<![\\p{L}\\p{N}_])%@(?![\\p{L}\\p{N}_])", escaped];
        if ([text rangeOfString:pattern options:NSRegularExpressionSearch].location != NSNotFound) {
            [addresses addObject:self.mentions[token]];
        }
    }
    NSString *mentions = JSONString(addresses.array) ?: @"[]";
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        char *raw = reply ? ApplyLinkMessageAction((char *)accountPath.fileSystemRepresentation, (char *)chat.UTF8String,
            (char *)[reply[@"id"] UTF8String], "reply", (char *)text.UTF8String) :
            SendLinkTextWithMentions((char *)accountPath.fileSystemRepresentation, (char *)chat.UTF8String,
                (char *)text.UTF8String, (char *)mentions.UTF8String);
        NSString *error = raw ? [NSString stringWithUTF8String:raw] : nil;
        free(raw);
        dispatch_async(dispatch_get_main_queue(), ^{
            self.sending = NO;
            if (!error && reply && [self.replyTarget isEqualToDictionary:reply]) [self clearReply];
            if (!error && [[self.draft.text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] isEqualToString:text]) {
                self.draft.text = @"";
                [self.mentions removeAllObjects];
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

- (void)clearReply {
    self.replyTarget = nil;
    self.replyPreview.hidden = YES;
}

- (void)replyToMessage:(NSDictionary *)entry {
    if (!self.send.enabled) return;
    self.replyTarget = entry;
    [self.replyPreview setTitle:[@"×   " stringByAppendingString:entry[@"text"] ?: @"Mensagem"] forState:UIControlStateNormal];
    self.replyPreview.hidden = NO;
    [self.draft becomeFirstResponder];
}

- (UISwipeActionsConfiguration *)tableView:(UITableView *)tableView leadingSwipeActionsConfigurationForRowAtIndexPath:(NSIndexPath *)indexPath {
    NSDictionary *entry = self.messages[indexPath.row];
    if ([entry[@"revoked"] boolValue] || !self.send.enabled) return nil;
    UIContextualAction *reply = [UIContextualAction contextualActionWithStyle:UIContextualActionStyleNormal
        title:@"Responder" handler:^(UIContextualAction *action, UIView *view, void (^completion)(BOOL)) {
            completion(YES);
            [self replyToMessage:entry];
        }];
    reply.backgroundColor = Color(0x075E54);
    return [UISwipeActionsConfiguration configurationWithActions:@[reply]];
}

- (void)applyMessageAction:(NSString *)action entry:(NSDictionary *)entry value:(NSString *)value {
    NSString *path = self.accountPath, *chat = self.chat, *identifier = entry[@"id"];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        char *raw = ApplyLinkMessageAction((char *)path.fileSystemRepresentation, (char *)chat.UTF8String,
            (char *)identifier.UTF8String, (char *)action.UTF8String, (char *)(value ?: @"").UTF8String);
        NSString *error = raw ? [NSString stringWithUTF8String:raw] : nil;
        free(raw);
        dispatch_async(dispatch_get_main_queue(), ^{
            if (error && self.view.window) [self notice:error];
            [self refresh];
        });
    });
}

- (void)messageMenu:(UILongPressGestureRecognizer *)press {
    if (press.state != UIGestureRecognizerStateBegan || self.presentedViewController) return;
    CGPoint point = [press locationInView:self.table];
    NSIndexPath *index = [self.table indexPathForRowAtPoint:point];
    if (!index || index.row >= (NSInteger)self.messages.count) return;
    NSDictionary *entry = self.messages[index.row];
    if ([entry[@"revoked"] boolValue]) return;
    UIAlertController *menu = [UIAlertController alertControllerWithTitle:nil message:nil preferredStyle:UIAlertControllerStyleActionSheet];
    [menu addAction:[UIAlertAction actionWithTitle:@"Responder" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        [self replyToMessage:entry];
    }]];
    NSArray *options = @[
        @[[entry[@"starred"] boolValue] ? @"Tirar dos favoritos" : @"Favoritar", [entry[@"starred"] boolValue] ? @"unstar" : @"star"],
        @[[entry[@"pinned"] boolValue] ? @"Desafixar para todos" : @"Fixar para todos por 7 dias", [entry[@"pinned"] boolValue] ? @"unpin" : @"pin"]
    ];
    for (NSArray *option in options) {
        [menu addAction:[UIAlertAction actionWithTitle:option[0] style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
            [self applyMessageAction:option[1] entry:entry value:nil];
        }]];
    }
    [menu addAction:[UIAlertAction actionWithTitle:@"Reagir" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        [self presentMessageChoice:@"Reagir" action:@"react" entry:entry];
    }]];
    [menu addAction:[UIAlertAction actionWithTitle:@"Encaminhar" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        [self presentMessageChoice:@"Encaminhar para" action:@"forward" entry:entry];
    }]];
    if ([entry[@"outgoing"] boolValue]) {
        if ([self.chat hasSuffix:@"@g.us"]) {
            [menu addAction:[UIAlertAction actionWithTitle:@"Dados da mensagem" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
                [self openGroupReceipts:entry];
            }]];
        }
        if (![entry[@"kind"] length]) {
            [menu addAction:[UIAlertAction actionWithTitle:@"Editar" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
                [self presentMessageChoice:@"Editar mensagem" action:@"edit" entry:entry];
            }]];
        }
        [menu addAction:[UIAlertAction actionWithTitle:@"Apagar para todos" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *action) {
            [self presentMessageChoice:@"Apagar para todos?" action:@"revoke" entry:entry];
        }]];
    }
    [menu addAction:[UIAlertAction actionWithTitle:@"Cancelar" style:UIAlertActionStyleCancel handler:nil]];
    menu.popoverPresentationController.sourceView = self.table;
    menu.popoverPresentationController.sourceRect = CGRectMake(point.x, point.y, 1, 1);
    [self presentViewController:menu animated:YES completion:nil];
}

- (void)presentMessageChoice:(NSString *)title action:(NSString *)action entry:(NSDictionary *)entry {
    BOOL forward = [action isEqualToString:@"forward"], react = [action isEqualToString:@"react"];
    BOOL edit = [action isEqualToString:@"edit"];
    if (forward) {
        [self chooseForwardDestinationFor:entry];
        return;
    }
    UIAlertController *choice = [UIAlertController alertControllerWithTitle:title message:nil
        preferredStyle:react ? UIAlertControllerStyleActionSheet : UIAlertControllerStyleAlert];
    if (react) {
        for (NSString *emoji in @[@"👍", @"❤️", @"😂", @"😮", @"😢", @"🙏"]) {
            [choice addAction:[UIAlertAction actionWithTitle:emoji style:UIAlertActionStyleDefault handler:^(UIAlertAction *item) {
                [self applyMessageAction:action entry:entry value:emoji];
            }]];
        }
        if ([entry[@"reaction"] length]) {
            [choice addAction:[UIAlertAction actionWithTitle:@"Remover reação" style:UIAlertActionStyleDefault handler:^(UIAlertAction *item) {
                [self applyMessageAction:action entry:entry value:@""];
            }]];
        }
    } else {
        if (edit) [choice addTextFieldWithConfigurationHandler:^(UITextField *field) { field.text = entry[@"text"]; }];
        __weak UIAlertController *weakChoice = choice;
        [choice addAction:[UIAlertAction actionWithTitle:edit ? @"Salvar" : @"Apagar"
            style:edit ? UIAlertActionStyleDefault : UIAlertActionStyleDestructive handler:^(UIAlertAction *item) {
                [self applyMessageAction:action entry:entry value:weakChoice.textFields.firstObject.text];
            }]];
    }
    [choice addAction:[UIAlertAction actionWithTitle:@"Cancelar" style:UIAlertActionStyleCancel handler:nil]];
    choice.popoverPresentationController.sourceView = self.view;
    choice.popoverPresentationController.sourceRect = CGRectMake(CGRectGetMidX(self.view.bounds), CGRectGetMidY(self.view.bounds), 1, 1);
    [self presentViewController:choice animated:YES completion:nil];
}

- (void)chooseForwardDestinationFor:(NSDictionary *)entry {
    NSString *path = self.accountPath;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSArray *chats = DecodeJSON(ReadLinkChats((char *)path.fileSystemRepresentation));
        NSMutableArray *destinations = [NSMutableArray array];
        for (NSDictionary *chat in chats) {
            if ([chat[@"locked"] boolValue]) continue;
            [destinations addObject:@{@"text": chat[@"peer"], @"chat": chat[@"chat"], @"time": chat[@"time"]}];
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            if (self.navigationController.topViewController != self) return;
            if (!destinations.count) { [self notice:@"Nenhuma conversa disponível para encaminhar."]; return; }
            RetroGalleryController *picker = [[RetroGalleryController alloc] initWithStyle:UITableViewStylePlain];
            picker.title = @"Encaminhar para";
            picker.headings = @[@"Conversas"];
            picker.sections = @[destinations];
            __weak RetroGalleryController *weakPicker = picker;
            __weak typeof(self) weakSelf = self;
            picker.openAttachment = ^(NSDictionary *destination) {
                UIAlertController *confirm = [UIAlertController alertControllerWithTitle:@"Encaminhar mensagem?"
                    message:destination[@"text"] preferredStyle:UIAlertControllerStyleAlert];
                [confirm addAction:[UIAlertAction actionWithTitle:@"Cancelar" style:UIAlertActionStyleCancel handler:nil]];
                [confirm addAction:[UIAlertAction actionWithTitle:@"Encaminhar" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
                    [weakSelf.navigationController popViewControllerAnimated:YES];
                    [weakSelf applyMessageAction:@"forward" entry:entry value:destination[@"chat"]];
                }]];
                [weakPicker presentViewController:confirm animated:YES completion:nil];
            };
            [self.navigationController pushViewController:picker animated:YES];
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
    NSString *hint = [self audioActionForEntry:entry] ?: @"Toque para abrir";
    body.text = attachment ? [NSString stringWithFormat:@"%@\n%@", entry[@"text"], hint] : entry[@"text"];
    body.numberOfLines = 0;
    body.font = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
    UILabel *sender = [[UILabel alloc] init];
    sender.text = entry[@"sender"];
    sender.hidden = outgoing || sender.text.length == 0;
    sender.textColor = Color(0x075E54);
    sender.font = [UIFont systemFontOfSize:12 weight:UIFontWeightSemibold];
    UILabel *time = [[UILabel alloc] init];
    NSInteger delivery = [entry[@"delivery"] integerValue];
    NSString *ticks = outgoing ? (delivery >= 4 ? @"  ✓✓·" : delivery > 1 ? @"  ✓✓" : @"  ✓") : @"";
    time.text = [NSString stringWithFormat:@"%@%@%@%@%@", [entry[@"pinned"] boolValue] ? @"Fixada · " : @"",
        [entry[@"starred"] boolValue] ? @"★ " : @"", [entry[@"edited"] boolValue] ? @"Editada · " : @"",
        MessageTime(entry[@"time"]), ticks];
    time.textColor = Color(0x52615E);
    if (delivery == 3 || delivery == 5) time.textColor = Color(0x056B91);
    NSArray *status = @[@"", @"Enviada", @"Entregue", @"Lida", @"Entregue a participante", @"Lida por participante"];
    if (outgoing && delivery >= 0 && delivery < (NSInteger)status.count) {
        time.accessibilityLabel = [NSString stringWithFormat:@"%@ %@", MessageTime(entry[@"time"]), status[delivery]];
    }
    time.font = [UIFont preferredFontForTextStyle:UIFontTextStyleCaption2];
    time.textAlignment = NSTextAlignmentRight;
    UILabel *quote = [[UILabel alloc] init];
    quote.text = [entry[@"quoted"] length] ? [@"↳ " stringByAppendingString:entry[@"quoted"]] : nil;
    quote.hidden = !quote.text.length;
    quote.numberOfLines = 2;
    quote.textColor = Color(0x075E54);
    quote.font = [UIFont preferredFontForTextStyle:UIFontTextStyleCaption1];
    UILabel *reaction = [[UILabel alloc] init];
    reaction.text = entry[@"reaction"];
    reaction.hidden = !reaction.text.length;
    UIStackView *tile = [[UIStackView alloc] initWithArrangedSubviews:@[sender, quote, body, reaction, time]];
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
#include "RetroCapture.inc"
@end

@interface RetroHomeController : UIViewController <UITableViewDataSource, UITableViewDelegate, UISearchBarDelegate>
@property (nonatomic) NSInteger chatFilter;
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
@property (nonatomic, copy) NSString *removingAccountID;
@property (nonatomic, strong) UISearchBar *searchEntry;
- (void)openNotice:(NSDictionary *)notice;
@end

@implementation RetroHomeController

- (void)pruneExpiredPreviewFiles {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSFileManager *files = NSFileManager.defaultManager;
        NSURL *cache = [files URLsForDirectory:NSCachesDirectory inDomains:NSUserDomainMask].firstObject;
        NSString *prefix = @"retrozap-media-expiring-";
        NSTimeInterval now = NSDate.date.timeIntervalSince1970;
        for (NSURL *entry in [files contentsOfDirectoryAtURL:cache includingPropertiesForKeys:nil options:0 error:NULL]) {
            NSString *name = entry.lastPathComponent;
            if (![name hasPrefix:prefix]) continue;
            NSString *deadline = [[name substringFromIndex:prefix.length] componentsSeparatedByString:@"-"].firstObject;
            long long seconds = deadline.longLongValue;
            if (seconds > 0 && seconds <= now) [files removeItemAtURL:entry error:NULL];
        }
    });
}

- (void)viewDidLoad {
    [super viewDidLoad];
    [self pruneExpiredPreviewFiles];
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(pruneExpiredPreviewFiles)
        name:UIApplicationWillEnterForegroundNotification object:nil];
    self.view.backgroundColor = Color(0xF5F7F6);
    self.view.tintColor = Color(0x075E54);
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    self.accounts = [defaults arrayForKey:@"RetroZapAccounts"] ?:
        @[@{@"id": @"principal", @"name": @"Conta principal"}];
    self.paths = [NSMutableDictionary dictionary];
    NSString *preferred = [defaults stringForKey:@"RetroZapActiveAccount"];
    self.activeID = nil;
    for (NSDictionary *entry in self.accounts) {
        if ([entry[@"id"] isEqualToString:preferred]) self.activeID = preferred;
    }
    if (!self.activeID) self.activeID = self.accounts.firstObject[@"id"];
    [self prepareLayout];
    for (NSDictionary *entry in self.accounts) {
        if (![entry[@"id"] isEqualToString:self.activeID] && [entry[@"linked"] boolValue]) {
            NSString *path = [self pathForAccount:entry[@"id"]];
            if (path) StartLinkSession((char *)path.fileSystemRepresentation);
        }
    }
    if (self.activeID) [self openAccount:self.activeID];
    else [self showAccounts];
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
    if (!account.length || [account isEqualToString:self.removingAccountID]) return;
    self.activeID = account;
    self.storedChats = nil;
    self.activePath = [self pathForAccount:account];
    [[NSUserDefaults standardUserDefaults] setObject:account forKey:@"RetroZapActiveAccount"];
    [self connectActive];
    [self showChats];
}

- (NSString *)pathForAccount:(NSString *)account {
    if (!account.length || [account isEqualToString:self.removingAccountID]) return nil;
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
    if (!self.activeID.length) {
        [self showAccounts];
        return;
    }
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
    NSString *name;
    NSUInteger number = self.accounts.count + 1;
    do {
        name = [NSString stringWithFormat:@"Conta %lu", (unsigned long)number++];
    } while ([[self.accounts valueForKey:@"name"] containsObject:name]);
    NSDictionary *entry = @{@"id": [NSUUID UUID].UUIDString, @"name": name};
    self.accounts = [self.accounts arrayByAddingObject:entry];
    [[NSUserDefaults standardUserDefaults] setObject:self.accounts forKey:@"RetroZapAccounts"];
    [self openAccount:entry[@"id"]];
}

- (void)accountOptions:(NSDictionary *)row {
    NSString *identifier = row[@"id"];
    if (!identifier.length || self.removingAccountID || self.presentedViewController) return;
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:row[@"title"]
        message:nil preferredStyle:UIAlertControllerStyleActionSheet];
    [sheet addAction:[UIAlertAction actionWithTitle:@"Renomear conexão" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        [self renameAccount:identifier currentName:row[@"title"]];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"Excluir conexão" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *action) {
        [self confirmRemoveAccount:identifier name:row[@"title"]];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"Cancelar" style:UIAlertActionStyleCancel handler:nil]];
    sheet.popoverPresentationController.sourceView = self.table;
    sheet.popoverPresentationController.sourceRect = CGRectMake(CGRectGetMidX(self.table.bounds), CGRectGetMidY(self.table.bounds), 1, 1);
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)renameAccount:(NSString *)identifier currentName:(NSString *)currentName {
    UIAlertController *prompt = [UIAlertController alertControllerWithTitle:@"Renomear conexão"
        message:nil preferredStyle:UIAlertControllerStyleAlert];
    [prompt addTextFieldWithConfigurationHandler:^(UITextField *field) { field.text = currentName; }];
    [prompt addAction:[UIAlertAction actionWithTitle:@"Cancelar" style:UIAlertActionStyleCancel handler:nil]];
    __weak UIAlertController *weakPrompt = prompt;
    [prompt addAction:[UIAlertAction actionWithTitle:@"Salvar" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        NSString *name = [weakPrompt.textFields.firstObject.text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (!name.length) return;
        NSMutableArray *updated = [self.accounts mutableCopy];
        NSUInteger index = [updated indexOfObjectPassingTest:^BOOL(NSDictionary *entry, NSUInteger index, BOOL *stop) {
            return [entry[@"id"] isEqualToString:identifier];
        }];
        if (index == NSNotFound) return;
        NSMutableDictionary *entry = [updated[index] mutableCopy];
        entry[@"name"] = name;
        updated[index] = entry;
        self.accounts = updated;
        [NSUserDefaults.standardUserDefaults setObject:updated forKey:@"RetroZapAccounts"];
        [self refresh];
    }]];
    [self presentViewController:prompt animated:YES completion:nil];
}

- (void)confirmRemoveAccount:(NSString *)identifier name:(NSString *)name {
    if (self.removingAccountID) return;
    UIAlertController *prompt = [UIAlertController alertControllerWithTitle:@"Excluir conexão?"
        message:[NSString stringWithFormat:@"A conexão “%@” e o histórico dela serão removidos deste iPod.", name]
        preferredStyle:UIAlertControllerStyleAlert];
    [prompt addAction:[UIAlertAction actionWithTitle:@"Cancelar" style:UIAlertActionStyleCancel handler:nil]];
    [prompt addAction:[UIAlertAction actionWithTitle:@"Excluir do iPod" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *action) {
        [self removeAccount:identifier];
    }]];
    [self presentViewController:prompt animated:YES completion:nil];
}

- (void)removeAccount:(NSString *)identifier {
    NSString *path = [self pathForAccount:identifier];
    if (!path.length || self.removingAccountID) return;
    self.removingAccountID = identifier;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        char *raw = RemoveLocalLinkAccount((char *)path.fileSystemRepresentation);
        NSString *error = raw ? [NSString stringWithUTF8String:raw] : nil;
        free(raw);
        dispatch_async(dispatch_get_main_queue(), ^{
            self.removingAccountID = nil;
            if (error) {
                UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Excluir conexão"
                    message:error preferredStyle:UIAlertControllerStyleAlert];
                [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
                [self presentViewController:alert animated:YES completion:nil];
                return;
            }
            NSMutableArray *remaining = [NSMutableArray array];
            for (NSDictionary *entry in self.accounts) {
                if (![entry[@"id"] isEqualToString:identifier]) [remaining addObject:entry];
            }
            self.accounts = remaining;
            [self.paths removeObjectForKey:identifier];
            NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
            [defaults setObject:remaining forKey:@"RetroZapAccounts"];
            if ([self.activeID isEqualToString:identifier]) {
                NSString *next = remaining.firstObject[@"id"];
                self.activeID = nil;
                self.activePath = nil;
                self.storedChats = nil;
                self.chatRevision++;
                [defaults removeObjectForKey:@"RetroZapActiveAccount"];
                if (next) [self openAccount:next];
            }
            [self showAccounts];
        });
    });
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
            if ((self.chatFilter == 1 && [message[@"unread"] integerValue] == 0) ||
                (self.chatFilter == 2 && !group) || (self.chatFilter == 3 && group)) continue;
            [rows addObject:@{@"chat": message[@"chat"], @"title": message[@"peer"], @"locked": message[@"locked"] ?: @NO,
                              @"pinned": message[@"pinned"] ?: @NO, @"muted": message[@"muted"] ?: @NO,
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
        if (self.navigationItem.leftBarButtonItem.action != @selector(addAccount)) {
            self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemAdd
                target:self action:@selector(addAccount)];
            self.navigationItem.leftBarButtonItem.accessibilityLabel = @"Adicionar conta";
        }
        if (self.navigationItem.rightBarButtonItem.action != @selector(showBlockedContacts)) {
            self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithTitle:@"Bloqueados"
                style:UIBarButtonItemStylePlain target:self action:@selector(showBlockedContacts)];
        }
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
        if (self.navigationItem.leftBarButtonItem.action != @selector(chooseChatFilter)) {
            self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc] initWithTitle:@"Filtrar"
                style:UIBarButtonItemStylePlain target:self action:@selector(chooseChatFilter)];
        }
        self.navigationItem.leftBarButtonItem.title = @[@"Filtrar", @"Não lidas", @"Grupos", @"Individuais"][self.chatFilter];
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

- (void)showBlockedContacts {
    NSString *path = self.activePath;
    if (!path || self.presentedViewController) return;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSArray *contacts = DecodeJSON(ReadLinkBlockedContacts((char *)path.fileSystemRepresentation));
        dispatch_async(dispatch_get_main_queue(), ^{
            if (![self.activePath isEqualToString:path] || !self.showingAccounts || self.presentedViewController) return;
            NSString *message = contacts.count ? @"Selecione um contato para desbloquear." :
                (contacts ? @"Nenhum contato bloqueado nesta conta." : @"Conecte a conta para consultar a lista.");
            UIAlertController *list = [UIAlertController alertControllerWithTitle:@"Contatos bloqueados" message:message
                preferredStyle:contacts.count ? UIAlertControllerStyleActionSheet : UIAlertControllerStyleAlert];
            for (NSDictionary *contact in contacts) {
                [list addAction:[UIAlertAction actionWithTitle:contact[@"name"] style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
                    [self confirmUnblockContact:contact path:path];
                }]];
            }
            [list addAction:[UIAlertAction actionWithTitle:contacts.count ? @"Cancelar" : @"OK" style:UIAlertActionStyleCancel handler:nil]];
            list.popoverPresentationController.barButtonItem = self.navigationItem.rightBarButtonItem;
            [self presentViewController:list animated:YES completion:nil];
        });
    });
}

- (void)confirmUnblockContact:(NSDictionary *)contact path:(NSString *)path {
    if (![self.activePath isEqualToString:path]) return;
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Desbloquear contato?"
        message:contact[@"name"] preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"Cancelar" style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"Desbloquear" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            char *raw = SetLinkContactBlocked((char *)path.fileSystemRepresentation, (char *)[contact[@"id"] UTF8String], 0);
            NSString *error = raw ? [NSString stringWithUTF8String:raw] : nil;
            free(raw);
            dispatch_async(dispatch_get_main_queue(), ^{
                if (![self.activePath isEqualToString:path] || !self.view.window || self.presentedViewController) return;
                if (!error) { [self showBlockedContacts]; return; }
                UIAlertController *result = [UIAlertController alertControllerWithTitle:@"RetroZap" message:error
                    preferredStyle:UIAlertControllerStyleAlert];
                [result addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
                [self presentViewController:result animated:YES completion:nil];
            });
        });
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)chooseChatFilter {
    UIAlertController *menu = [UIAlertController alertControllerWithTitle:@"Filtrar conversas" message:nil preferredStyle:UIAlertControllerStyleActionSheet];
    NSArray *titles = @[@"Todas", @"Não lidas", @"Grupos", @"Individuais"];
    for (NSInteger index = 0; index < (NSInteger)titles.count; index++) {
        [menu addAction:[UIAlertAction actionWithTitle:titles[index] style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
            self.chatFilter = index;
            [self refresh];
        }]];
    }
    [menu addAction:[UIAlertAction actionWithTitle:@"Cancelar" style:UIAlertActionStyleCancel handler:nil]];
    menu.popoverPresentationController.barButtonItem = self.navigationItem.leftBarButtonItem;
    [self presentViewController:menu animated:YES completion:nil];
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
    if (press.state != UIGestureRecognizerStateBegan || self.table.isEditing) return;
    NSIndexPath *index = [self.table indexPathForRowAtPoint:[press locationInView:self.table]];
    if (!index || index.row >= (NSInteger)self.rows.count) return;
    NSDictionary *row = self.rows[index.row];
    if (self.showingAccounts) { [self accountOptions:row]; return; }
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
    if (chats.count == 1) {
        NSDictionary *entry = nil;
        for (NSDictionary *row in self.rows) {
            if ([row[@"chat"] isEqualToString:chats.firstObject]) {
                entry = row;
                break;
            }
        }
        BOOL pinned = [entry[@"pinned"] boolValue], muted = [entry[@"muted"] boolValue];
        BOOL locked = [entry[@"locked"] boolValue];
        NSArray *options = @[@[pinned ? @"Desafixar" : @"Fixar", pinned ? @"unpin" : @"pin"],
                             @[muted ? @"Reativar avisos" : @"Silenciar", muted ? @"unmute" : @"mute"],
                             @[@"Marcar como não lida", @"unread"]];
        for (NSArray *option in options) {
            [menu addAction:[UIAlertAction actionWithTitle:option[0] style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
                [weakSelf applyChatAction:option[1] chats:chats path:path];
            }]];
        }
        [menu addAction:[UIAlertAction actionWithTitle:locked ? @"Desproteger conversa" : @"Proteger conversa"
            style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
                [weakSelf authenticateConversation:^{
                    [weakSelf applyChatAction:locked ? @"unlock" : @"lock" chats:chats path:path];
                }];
            }]];
    }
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
        BOOL groupAction = [@[@"archive", @"restore", @"delete"] containsObject:action];
        char *raw = groupAction ? ApplyLinkChatAction((char *)path.fileSystemRepresentation, (char *)action.UTF8String,
                                        (char *)selection.UTF8String) :
            ApplyLinkChatOption((char *)path.fileSystemRepresentation, (char *)chats.firstObject.UTF8String, (char *)action.UTF8String);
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
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:@"Nova conversa" message:nil preferredStyle:UIAlertControllerStyleActionSheet];
    [sheet addAction:[UIAlertAction actionWithTitle:@"Novo grupo" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        [self createGroupPrompt];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"Novo contato" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        [self openNewContact];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"Cancelar" style:UIAlertActionStyleCancel handler:nil]];
    sheet.popoverPresentationController.sourceView = self.view;
    sheet.popoverPresentationController.sourceRect = CGRectMake(CGRectGetMidX(self.view.bounds), CGRectGetMaxY(self.view.bounds) - 50, 1, 1);
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)createGroupPrompt {
    NSString *path = self.activePath;
    UIAlertController *prompt = [UIAlertController alertControllerWithTitle:@"Novo grupo"
        message:@"Separe os números por vírgula e inclua o código do país e o DDD." preferredStyle:UIAlertControllerStyleAlert];
    [prompt addTextFieldWithConfigurationHandler:^(UITextField *field) { field.placeholder = @"Nome do grupo"; }];
    [prompt addTextFieldWithConfigurationHandler:^(UITextField *field) {
        field.placeholder = @"+55 11 99999-0000, +55 21 …";
        field.keyboardType = UIKeyboardTypeNumbersAndPunctuation;
    }];
    [prompt addAction:[UIAlertAction actionWithTitle:@"Cancelar" style:UIAlertActionStyleCancel handler:nil]];
    __weak UIAlertController *weakPrompt = prompt;
    [prompt addAction:[UIAlertAction actionWithTitle:@"Criar grupo" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        NSString *name = weakPrompt.textFields.firstObject.text ?: @"";
        NSString *numbers = weakPrompt.textFields.lastObject.text ?: @"";
        NSMutableArray *members = [NSMutableArray array];
        for (NSString *number in [numbers componentsSeparatedByString:@","]) {
            char *raw = NormalizeLinkRecipient((char *)number.UTF8String);
            if (!raw) { [self showInvalidNumber]; return; }
            [members addObject:[NSString stringWithUTF8String:raw]];
            free(raw);
        }
        NSString *encoded = JSONString(members);
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            NSDictionary *result = DecodeJSON(CreateLinkGroup((char *)path.fileSystemRepresentation, (char *)name.UTF8String, (char *)encoded.UTF8String));
            dispatch_async(dispatch_get_main_queue(), ^{
                if (![self.activePath isEqualToString:path]) return;
                NSString *message = result[@"error"] ?: result[@"warning"];
                if (!result[@"chat"] || message) {
                    UIAlertController *alert = [UIAlertController alertControllerWithTitle:result[@"chat"] ? @"Grupo criado" : @"Novo grupo"
                        message:message ?: @"Não foi possível criar o grupo." preferredStyle:UIAlertControllerStyleAlert];
                    [alert addAction:[UIAlertAction actionWithTitle:result[@"chat"] ? @"Abrir grupo" : @"OK"
                        style:UIAlertActionStyleDefault handler:^(UIAlertAction *item) {
                            if (result[@"chat"]) [self openChat:result[@"chat"] title:result[@"name"]];
                        }]];
                    [self presentViewController:alert animated:YES completion:nil];
                    return;
                }
                [self openChat:result[@"chat"] title:result[@"name"]];
            });
        });
    }]];
    [self presentViewController:prompt animated:YES completion:nil];
}

- (void)openNewContact {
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

- (void)authenticateConversation:(void (^)(void))completion {
    LAContext *context = [[LAContext alloc] init];
    LAPolicy policy = LAPolicyDeviceOwnerAuthentication;
    if (![context canEvaluatePolicy:policy error:NULL]) {
        UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Conversa protegida"
            message:@"Configure um código de acesso no iPod para usar esta opção." preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
        [self presentViewController:alert animated:YES completion:nil];
        return;
    }
    [context evaluatePolicy:policy localizedReason:@"Autorize o acesso à conversa do RetroZap."
        reply:^(BOOL success, NSError *error) {
            if (success) dispatch_async(dispatch_get_main_queue(), completion);
        }];
}

- (void)openChat:(NSString *)chat title:(NSString *)title {
    [self openChat:chat title:title anchor:nil path:self.activePath];
}

- (void)openChat:(NSString *)chat title:(NSString *)title anchor:(NSString *)anchor path:(NSString *)path {
    if (!chat.length || !path.length) return;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        int locked = ReadLinkChatLock((char *)path.fileSystemRepresentation, (char *)chat.UTF8String);
        dispatch_async(dispatch_get_main_queue(), ^{
            if (![self.activePath isEqualToString:path] || (!self.view.window && !anchor.length)) return;
            if (locked < 0) return;
            void (^open)(void) = ^{
                if (![self.activePath isEqualToString:path]) return;
                [self showChatController:chat title:title anchor:anchor path:path protectedChat:locked != 0];
            };
            if (locked) [self authenticateConversation:open];
            else open();
        });
    });
}

- (void)showChatController:(NSString *)chat title:(NSString *)title anchor:(NSString *)anchor path:(NSString *)path protectedChat:(BOOL)protectedChat {
    RetroChatController *controller = [[RetroChatController alloc] init];
    controller.accountPath = path;
    controller.chat = chat;
    controller.title = protectedChat ? @"Conversa protegida" : title;
    controller.protectedChat = protectedChat;
    controller.historyAnchor = anchor;
    if (anchor.length) [self.navigationController setViewControllers:@[self, controller] animated:YES];
    else [self.navigationController pushViewController:controller animated:YES];
}

- (void)searchAllChats {
    if (!self.activePath) return;
    RetroSearchController *search = [[RetroSearchController alloc] initWithStyle:UITableViewStylePlain];
    search.accountPath = self.activePath;
    NSString *path = self.activePath;
    __weak typeof(self) weakSelf = self;
    search.openMatch = ^(NSDictionary *result) {
        [weakSelf openChat:result[@"chat"] title:result[@"peer"] anchor:result[@"id"] path:path];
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
    return self.rows[indexPath.row][self.showingAccounts ? @"id" : @"chat"] != nil;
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
    NSDictionary *row = self.rows[indexPath.row];
    if (self.showingAccounts && row[@"id"] && !self.removingAccountID) {
        UIContextualAction *edit = [UIContextualAction contextualActionWithStyle:UIContextualActionStyleNormal
            title:@"Gerenciar" handler:^(UIContextualAction *action, UIView *view, void (^completion)(BOOL)) {
                completion(YES);
                [self accountOptions:row];
            }];
        edit.backgroundColor = Color(0x128C7E);
        UISwipeActionsConfiguration *config = [UISwipeActionsConfiguration configurationWithActions:@[edit]];
        config.performsFirstActionWithFullSwipe = NO;
        return config;
    }
    NSString *chat = row[@"chat"];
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
    NSString *prefix = [NSString stringWithFormat:@"%@%@", [row[@"pinned"] boolValue] ? @"Fixada · " : @"",
                         [row[@"muted"] boolValue] ? @"Silenciada · " : @""];
    cell.detailTextLabel.text = time.length ? [NSString stringWithFormat:@"%@%@  ·  %@", prefix, time, row[@"subtitle"]] :
        [prefix stringByAppendingString:row[@"subtitle"] ?: @""];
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
