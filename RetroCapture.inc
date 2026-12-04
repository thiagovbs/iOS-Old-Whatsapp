#ifdef RETRO_CAPTURE_PROPERTIES
@property (nonatomic, strong) AVAudioRecorder *voiceRecorder;
@property (nonatomic, strong) UIAlertController *voiceControls;
@property (nonatomic) BOOL voiceReady;
@property (nonatomic, strong) AVAudioPlayer *chatAudioPlayer;
@property (nonatomic, strong) NSURL *chatAudioFile;
@property (nonatomic, copy) NSString *chatAudioID;
@property (nonatomic, strong) NSTimer *chatAudioExpiryTimer;
@property (nonatomic) NSUInteger chatAudioRequest;
#else

- (void)addCaptureActions:(UIAlertController *)choices {
    __weak typeof(self) weakSelf = self;
    [choices addAction:[UIAlertAction actionWithTitle:@"Câmera" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        [weakSelf choosePhotoSource:UIImagePickerControllerSourceTypeCamera];
    }]];
    [choices addAction:[UIAlertAction actionWithTitle:@"Fotos" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        [weakSelf choosePhotoSource:UIImagePickerControllerSourceTypePhotoLibrary];
    }]];
    [choices addAction:[UIAlertAction actionWithTitle:@"Gravar áudio" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        [weakSelf recordVoiceMessage];
    }]];
}

- (NSURL *)captureURLWithExtension:(NSString *)extension {
    NSString *name = [[@"retrozap-capture-" stringByAppendingString:NSUUID.UUID.UUIDString]
        stringByAppendingPathExtension:extension];
    return [[NSURL fileURLWithPath:NSTemporaryDirectory() isDirectory:YES] URLByAppendingPathComponent:name];
}

- (void)choosePhotoSource:(UIImagePickerControllerSourceType)source {
    if (![UIImagePickerController isSourceTypeAvailable:source]) {
        [self notice:@"Esta fonte de imagens não está disponível."];
        return;
    }
    if (source == UIImagePickerControllerSourceTypeCamera) {
        AVAuthorizationStatus status = [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeVideo];
        if (status == AVAuthorizationStatusDenied || status == AVAuthorizationStatusRestricted) {
            [self notice:@"Para tirar uma foto, permita o uso da câmera nos Ajustes."];
            return;
        }
    }
    UIImagePickerController *picker = [[UIImagePickerController alloc] init];
    picker.sourceType = source;
    NSArray<NSString *> *available = [UIImagePickerController availableMediaTypesForSourceType:source];
    NSMutableArray *formats = [NSMutableArray array];
    for (NSString *kind in @[@"public.image", @"public.movie"]) {
        if ([available containsObject:kind]) [formats addObject:kind];
    }
    if (!formats.count) {
        [self notice:@"Não há formatos disponíveis nesta fonte."];
        return;
    }
    picker.mediaTypes = formats;
    picker.videoQuality = UIImagePickerControllerQualityTypeMedium;
    picker.videoMaximumDuration = 60;
    picker.delegate = self;
    [self presentViewController:picker animated:YES completion:nil];
}

- (void)imagePickerControllerDidCancel:(UIImagePickerController *)picker {
    [picker dismissViewControllerAnimated:YES completion:nil];
}

- (void)imagePickerController:(UIImagePickerController *)picker didFinishPickingMediaWithInfo:(NSDictionary *)info {
    NSURL *movie = info[UIImagePickerControllerMediaURL];
    if (movie) {
        [self exportPickedVideo:movie picker:picker];
        return;
    }
    UIImage *image = info[UIImagePickerControllerOriginalImage];
    [picker dismissViewControllerAnimated:YES completion:^{
        if (!self.view.window || !image) return;
        if (!self.attach.enabled || self.sending) {
            [self notice:@"A conversa precisa estar conectada para enviar uma foto."];
            return;
        }
        NSURL *file = [self captureURLWithExtension:@"jpg"];
        // Bound working memory and output size on the iPod touch.
        CGFloat longestSide = MAX(image.size.width, image.size.height);
        CGFloat scale = longestSide > 1600 ? 1600 / longestSide : 1;
        CGSize size = CGSizeMake(round(image.size.width * scale), round(image.size.height * scale));
        UIGraphicsBeginImageContextWithOptions(size, YES, 1);
        [image drawInRect:(CGRect){CGPointZero, size}];
        UIImage *resized = UIGraphicsGetImageFromCurrentImageContext();
        UIGraphicsEndImageContext();
        NSData *jpeg = UIImageJPEGRepresentation(resized, 0.82);
        if (![jpeg writeToURL:file atomically:YES]) {
            [self notice:@"Não foi possível preparar a foto."];
            return;
        }
        [self sendAttachmentFile:file coordinates:nil kind:@"image"];
    }];
}

- (void)exportPickedVideo:(NSURL *)source picker:(UIImagePickerController *)picker {
    NSString *extension = source.pathExtension.length ? source.pathExtension : @"mov";
    NSURL *workingCopy = [self captureURLWithExtension:extension];
    if (![NSFileManager.defaultManager copyItemAtURL:source toURL:workingCopy error:NULL]) {
        [picker dismissViewControllerAnimated:YES completion:^{ [self notice:@"Não foi possível abrir o vídeo."]; }];
        return;
    }
    [picker dismissViewControllerAnimated:YES completion:^{
        NSURL *output = [self captureURLWithExtension:@"mp4"];
        AVURLAsset *asset = [AVURLAsset URLAssetWithURL:workingCopy options:nil];
        AVAssetExportSession *export = [[AVAssetExportSession alloc] initWithAsset:asset presetName:AVAssetExportPresetMediumQuality];
        if (![export.supportedFileTypes containsObject:AVFileTypeMPEG4]) {
            [NSFileManager.defaultManager removeItemAtURL:workingCopy error:NULL];
            [self notice:@"Não foi possível converter este vídeo para MP4."];
            return;
        }
        self.navigationItem.prompt = @"Preparando vídeo…";
        export.outputURL = output;
        export.outputFileType = AVFileTypeMPEG4;
        export.fileLengthLimit = 20 * 1024 * 1024;
        [export exportAsynchronouslyWithCompletionHandler:^{
            [NSFileManager.defaultManager removeItemAtURL:workingCopy error:NULL];
            dispatch_async(dispatch_get_main_queue(), ^{
                self.navigationItem.prompt = nil;
                if (export.status != AVAssetExportSessionStatusCompleted || self.navigationController.topViewController != self ||
                    UIApplication.sharedApplication.applicationState != UIApplicationStateActive) {
                    [NSFileManager.defaultManager removeItemAtURL:output error:NULL];
                    if (self.view.window && export.status != AVAssetExportSessionStatusCompleted) [self notice:@"Escolha um vídeo menor."];
                    return;
                }
                [self sendAttachmentFile:output coordinates:nil kind:@"video"];
            });
        }];
    }];
}

- (void)recordVoiceMessage {
    if (self.voiceRecorder || self.sending) return;
    __weak typeof(self) weakSelf = self;
    [[AVAudioSession sharedInstance] requestRecordPermission:^(BOOL granted) {
        dispatch_async(dispatch_get_main_queue(), ^{
            typeof(self) strongSelf = weakSelf;
            if (!strongSelf.view.window || strongSelf.navigationController.topViewController != strongSelf ||
                UIApplication.sharedApplication.applicationState == UIApplicationStateBackground) return;
            if (!granted) {
                [strongSelf notice:@"Para gravar áudio, permita o uso do microfone nos Ajustes."];
                return;
            }
            [strongSelf beginVoiceRecording];
        });
    }];
}

- (void)beginVoiceRecording {
    if (self.voiceRecorder || self.sending) return;
    self.chatAudioRequest++;
    [self endChatAudio];
    AVAudioSession *session = AVAudioSession.sharedInstance;
    NSURL *file = [self captureURLWithExtension:@"m4a"];
    NSDictionary *settings = @{AVFormatIDKey: @(kAudioFormatMPEG4AAC), AVSampleRateKey: @24000,
        AVNumberOfChannelsKey: @1, AVEncoderBitRateKey: @48000};
    if ([session setCategory:AVAudioSessionCategoryPlayAndRecord mode:AVAudioSessionModeDefault
                    options:AVAudioSessionCategoryOptionDefaultToSpeaker error:NULL] &&
        [session setActive:YES error:NULL]) {
        self.voiceRecorder = [[AVAudioRecorder alloc] initWithURL:file settings:settings error:NULL];
    }
    self.voiceRecorder.delegate = self;
    if (![self.voiceRecorder recordForDuration:120]) {
        self.voiceRecorder = nil;
        [NSFileManager.defaultManager removeItemAtURL:file error:NULL];
        [session setActive:NO withOptions:AVAudioSessionSetActiveOptionNotifyOthersOnDeactivation error:NULL];
        [self notice:@"Não foi possível iniciar a gravação."];
        return;
    }
    self.voiceReady = NO;
    self.voiceControls = [UIAlertController alertControllerWithTitle:@"Gravando áudio"
        message:@"Toque em Enviar para encerrar e enviar. Limite de 2 minutos."
        preferredStyle:UIAlertControllerStyleAlert];
    __weak typeof(self) weakSelf = self;
    [self.voiceControls addAction:[UIAlertAction actionWithTitle:@"Cancelar" style:UIAlertActionStyleCancel handler:^(UIAlertAction *action) {
        [weakSelf finishVoiceRecording:NO];
    }]];
    [self.voiceControls addAction:[UIAlertAction actionWithTitle:@"Enviar" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        [weakSelf finishVoiceRecording:YES];
    }]];
    [self presentViewController:self.voiceControls animated:YES completion:nil];
}

- (void)audioRecorderDidFinishRecording:(AVAudioRecorder *)recorder successfully:(BOOL)success {
    if (self.voiceRecorder != recorder) return;
    self.voiceReady = success;
    self.voiceControls.title = success ? @"Áudio gravado" : @"A gravação foi interrompida";
    self.voiceControls.message = success ? @"Envie o áudio ou descarte a gravação." : @"Toque em Cancelar para fechar.";
    if (!success) self.voiceControls.actions.lastObject.enabled = NO;
    [AVAudioSession.sharedInstance setActive:NO withOptions:AVAudioSessionSetActiveOptionNotifyOthersOnDeactivation error:NULL];
}

- (void)audioRecorderEncodeErrorDidOccur:(AVAudioRecorder *)recorder error:(NSError *)error {
    (void)error;
    [self audioRecorderDidFinishRecording:recorder successfully:NO];
}

- (void)finishVoiceRecording:(BOOL)send {
    AVAudioRecorder *recorder = self.voiceRecorder;
    if (!recorder) return;
    self.voiceRecorder = nil;
    self.voiceControls = nil;
    BOOL hasRecording = self.voiceReady || recorder.currentTime >= 0.25;
    self.voiceReady = NO;
    recorder.delegate = nil;
    [recorder stop];
    [AVAudioSession.sharedInstance setActive:NO withOptions:AVAudioSessionSetActiveOptionNotifyOthersOnDeactivation error:NULL];
    if (send && hasRecording && self.attach.enabled && !self.sending) {
        [self sendAttachmentFile:recorder.url coordinates:nil kind:@"audio"];
    } else {
        [NSFileManager.defaultManager removeItemAtURL:recorder.url error:NULL];
        if (send) [self notice:hasRecording ? @"A conversa precisa estar conectada para enviar um áudio."
                                            : @"A gravação está muito curta."];
    }
}

- (BOOL)isPlayableAudioEntry:(NSDictionary *)entry {
    NSString *kind = entry[@"kind"];
    return [kind isEqualToString:@"audio"] || [kind isEqualToString:@"voice"];
}

- (NSString *)audioActionForEntry:(NSDictionary *)entry {
    if (![self isPlayableAudioEntry:entry]) return nil;
    if ([self.chatAudioID isEqualToString:entry[@"id"]]) {
        return self.chatAudioPlayer.isPlaying ? @"❚❚ Pausar" : @"▶ Continuar";
    }
    return @"▶ Reproduzir";
}

- (void)removeChatAudioFile:(NSURL *)file {
    NSURL *folder = [file URLByDeletingLastPathComponent];
    if ([folder.lastPathComponent hasPrefix:@"retrozap-media-"]) {
        [NSFileManager.defaultManager removeItemAtURL:folder error:NULL];
    }
}

- (void)endChatAudio {
    [self.chatAudioExpiryTimer invalidate];
    self.chatAudioExpiryTimer = nil;
    AVAudioPlayer *player = self.chatAudioPlayer;
    self.chatAudioPlayer = nil;
    self.chatAudioID = nil;
    player.delegate = nil;
    [player stop];
    if (player) {
        [AVAudioSession.sharedInstance setActive:NO withOptions:AVAudioSessionSetActiveOptionNotifyOthersOnDeactivation error:NULL];
    }
    [self removeChatAudioFile:self.chatAudioFile];
    self.chatAudioFile = nil;
    if (player) [self.table reloadData];
}

- (void)toggleAudioEntry:(NSDictionary *)entry presenter:(UIViewController *)presenter {
    NSString *identifier = entry[@"id"];
    NSTimeInterval expiry = [entry[@"expiresAt"] doubleValue];
    if (expiry > 0 && expiry <= NSDate.date.timeIntervalSince1970) {
        if ([self.chatAudioID isEqualToString:identifier]) [self endChatAudio];
        [self refresh];
        return;
    }
    if ([self.chatAudioID isEqualToString:identifier]) {
        if (self.chatAudioPlayer.isPlaying) [self.chatAudioPlayer pause];
        else if (![self.chatAudioPlayer play]) {
            [self endChatAudio];
            [self notice:@"Não foi possível continuar a reprodução."];
        }
        [self.table reloadData];
        return;
    }
    if (self.downloading || self.voiceRecorder || !identifier.length) return;
    [self endChatAudio];
    [self.view endEditing:YES];
    self.downloading = YES;
    self.navigationItem.prompt = @"Baixando áudio…";
    NSUInteger request = ++self.chatAudioRequest;
    NSString *path = self.accountPath;
    NSString *chat = self.chat;
    NSURL *cache = [[NSFileManager.defaultManager URLsForDirectory:NSCachesDirectory inDomains:NSUserDomainMask] firstObject];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        char *file = NULL;
        char *raw = cache ? DownloadLinkAttachment((char *)path.fileSystemRepresentation, (char *)chat.UTF8String,
            (char *)identifier.UTF8String, (char *)cache.fileSystemRepresentation, &file) : NULL;
        NSString *error = raw ? [NSString stringWithUTF8String:raw] : nil;
        NSString *filename = file ? [NSString stringWithUTF8String:file] : nil;
        NSURL *audio = filename.length ? [NSURL fileURLWithPath:filename] : nil;
        free(raw);
        free(file);
        dispatch_async(dispatch_get_main_queue(), ^{
            self.downloading = NO;
            self.navigationItem.prompt = nil;
            if (self.chatAudioRequest != request || !presenter.view.window ||
                UIApplication.sharedApplication.applicationState == UIApplicationStateBackground ||
                (expiry > 0 && expiry <= NSDate.date.timeIntervalSince1970)) {
                [self removeChatAudioFile:audio];
                return;
            }
            if (!audio) {
                [self notice:error ?: @"Não foi possível baixar o áudio."];
                return;
            }
            [self playChatAudio:audio identifier:identifier expiresAt:expiry];
        });
    });
}

- (void)playChatAudio:(NSURL *)file identifier:(NSString *)identifier expiresAt:(NSTimeInterval)expiry {
    AVAudioSession *session = AVAudioSession.sharedInstance;
    AVAudioPlayer *player = [[AVAudioPlayer alloc] initWithContentsOfURL:file error:NULL];
    if (!player ||
        ![session setCategory:AVAudioSessionCategoryPlayback mode:AVAudioSessionModeDefault options:0 error:NULL] ||
        ![session setActive:YES error:NULL] ||
        ![player play]) {
        [session setActive:NO withOptions:AVAudioSessionSetActiveOptionNotifyOthersOnDeactivation error:NULL];
        [self removeChatAudioFile:file];
        [self notice:@"Não foi possível reproduzir este áudio."];
        return;
    }
    player.delegate = self;
    self.chatAudioPlayer = player;
    self.chatAudioFile = file;
    self.chatAudioID = identifier;
    if (expiry > 0) {
        __weak typeof(self) weakSelf = self;
        NSDate *deadline = [NSDate dateWithTimeIntervalSince1970:expiry];
        self.chatAudioExpiryTimer = [[NSTimer alloc] initWithFireDate:deadline interval:0 repeats:NO block:^(NSTimer *timer) {
            [weakSelf endChatAudio];
            [weakSelf refresh];
        }];
        [NSRunLoop.mainRunLoop addTimer:self.chatAudioExpiryTimer forMode:NSRunLoopCommonModes];
    }
    [self.table reloadData];
}

- (void)audioPlayerDidFinishPlaying:(AVAudioPlayer *)player successfully:(BOOL)success {
    if (self.chatAudioPlayer != player) return;
    [self endChatAudio];
    if (!success) [self notice:@"A reprodução do áudio foi interrompida."];
}

- (void)audioPlayerDecodeErrorDidOccur:(AVAudioPlayer *)player error:(NSError *)error {
    (void)error;
    [self audioPlayerDidFinishPlaying:player successfully:NO];
}

- (void)stopCaptureAndPlayback {
    self.chatAudioRequest++;
    [self.voiceControls dismissViewControllerAnimated:NO completion:nil];
    [self finishVoiceRecording:NO];
    [self endChatAudio];
}

#endif
