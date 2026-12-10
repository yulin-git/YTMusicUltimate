#import "FFMpegDownloader.h"

// Returns YES if the string contains Japanese kana (hiragana/katakana).
// Such strings are Japanese titles and must not be converted to Simplified.
static BOOL YTMUContainsJapaneseKana(NSString *string) {
    NSUInteger length = string.length;
    for (NSUInteger i = 0; i < length; i++) {
        unichar c = [string characterAtIndex:i];
        if ((c >= 0x3040 && c <= 0x309F) ||   // Hiragana
            (c >= 0x30A0 && c <= 0x30FF) ||   // Katakana (incl. ー and ・)
            (c >= 0x31F0 && c <= 0x31FF) ||   // Katakana phonetic extensions
            (c >= 0xFF66 && c <= 0xFF9D)) {   // Halfwidth katakana
            return YES;
        }
    }
    return NO;
}

// Converts Traditional Chinese characters to Simplified with ICU's
// Traditional-Simplified transform. Strings containing Japanese kana
// are returned unchanged.
static NSString *YTMUSimplifiedChinese(NSString *string) {
    if (string.length == 0 || YTMUContainsJapaneseKana(string)) {
        return string;
    }
    NSMutableString *mutable = [NSMutableString stringWithString:string];
    CFStringTransform((__bridge CFMutableStringRef)mutable, NULL, CFSTR("Traditional-Simplified"), false);
    return mutable;
}

@implementation FFMpegDownloader {

    Statistics *statistics;

}

- (void)statisticsCallback:(Statistics *)newStatistics {
    dispatch_async(dispatch_get_main_queue(), ^{
        self->statistics = newStatistics;
        [self updateProgressDialog];
    });
}

- (void)downloadAudio:(NSString *)audioURL {
    statistics = nil;
    [MobileFFmpegConfig resetStatistics];
    dispatch_async(dispatch_get_main_queue(), ^{
        [self setActive];
    });

    self.hud = [MBProgressHUD showHUDAddedTo:[UIApplication sharedApplication].keyWindow animated:YES];
    self.hud.mode = MBProgressHUDModeAnnularDeterminate;
    self.hud.label.text = LOC(@"DOWNLOADING");

    NSURL *documentsURL = [[[NSFileManager defaultManager] URLsForDirectory:NSDocumentDirectory inDomains:NSUserDomainMask] lastObject];
    NSURL *destinationURL = [documentsURL URLByAppendingPathComponent:[NSString stringWithFormat:@"%@.m4a", self.tempName]];
    NSURL *outputURL = [documentsURL URLByAppendingPathComponent:[NSString stringWithFormat:@"YTMusicUltimate/%@.m4a", self.mediaName]];
    NSURL *folderURL = [documentsURL URLByAppendingPathComponent:@"YTMusicUltimate"];
    [[NSFileManager defaultManager] createDirectoryAtURL:folderURL withIntermediateDirectories:YES attributes:nil error:nil];
    [[NSFileManager defaultManager] removeItemAtURL:destinationURL error:nil];

    [MobileFFmpegConfig setLogDelegate:self];
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        int returnCode = [MobileFFmpeg execute:[NSString stringWithFormat:@"-i %@ -c copy %@", audioURL, destinationURL]];

        NSURL *finalSourceURL = destinationURL;
        if (returnCode == RETURN_CODE_SUCCESS) {
            // Embed title/artist tags and cover art into the downloaded file.
            NSURL *taggedURL = [documentsURL URLByAppendingPathComponent:[NSString stringWithFormat:@"%@_tagged.m4a", self.tempName]];
            [[NSFileManager defaultManager] removeItemAtURL:taggedURL error:nil];

            NSString *coverPath = nil;
            if (self.coverURLString.length > 0) {
                NSData *coverData = [NSData dataWithContentsOfURL:[NSURL URLWithString:self.coverURLString]];
                if (coverData.length > 0) {
                    coverPath = [[documentsURL URLByAppendingPathComponent:[NSString stringWithFormat:@"%@_cover.img", self.tempName]] path];
                    [coverData writeToFile:coverPath atomically:YES];
                }
            }

            NSMutableArray *tagArgs = [NSMutableArray arrayWithObjects:@"-i", destinationURL.path, nil];
            if (coverPath) {
                [tagArgs addObjectsFromArray:@[@"-i", coverPath, @"-map", @"0:a", @"-map", @"1:v", @"-disposition:v", @"attached_pic"]];
            }
            // Copy audio as-is; re-encode cover to JPEG so any source format
            // (JPEG/PNG/WebP) embeds as a universally readable covr image.
            [tagArgs addObjectsFromArray:@[@"-c:a", @"copy"]];
            if (coverPath) {
                [tagArgs addObjectsFromArray:@[@"-c:v", @"mjpeg", @"-frames:v", @"1"]];
            }
            // Write tags in Simplified Chinese (Japanese titles untouched).
            NSString *tagTitle = YTMUSimplifiedChinese(self.songTitle);
            NSString *tagAuthor = YTMUSimplifiedChinese(self.songAuthor);
            if (tagTitle.length > 0) {
                [tagArgs addObjectsFromArray:@[@"-metadata", [NSString stringWithFormat:@"title=%@", tagTitle]]];
            }
            if (tagAuthor.length > 0) {
                [tagArgs addObjectsFromArray:@[@"-metadata", [NSString stringWithFormat:@"artist=%@", tagAuthor]]];
                [tagArgs addObjectsFromArray:@[@"-metadata", [NSString stringWithFormat:@"album_artist=%@", tagAuthor]]];
            }
            [tagArgs addObject:taggedURL.path];

            int tagReturnCode = [MobileFFmpeg executeWithArguments:tagArgs];
            if (tagReturnCode != RETURN_CODE_SUCCESS && coverPath) {
                // Retry without cover art (e.g. unsupported cover format).
                NSMutableArray *retryArgs = [NSMutableArray arrayWithObjects:@"-i", destinationURL.path, @"-c", @"copy", nil];
                if (tagTitle.length > 0) {
                    [retryArgs addObjectsFromArray:@[@"-metadata", [NSString stringWithFormat:@"title=%@", tagTitle]]];
                }
                if (tagAuthor.length > 0) {
                    [retryArgs addObjectsFromArray:@[@"-metadata", [NSString stringWithFormat:@"artist=%@", tagAuthor]]];
                    [retryArgs addObjectsFromArray:@[@"-metadata", [NSString stringWithFormat:@"album_artist=%@", tagAuthor]]];
                }
                [retryArgs addObject:taggedURL.path];
                tagReturnCode = [MobileFFmpeg executeWithArguments:retryArgs];
            }
            if (tagReturnCode == RETURN_CODE_SUCCESS && [[NSFileManager defaultManager] fileExistsAtPath:taggedURL.path]) {
                finalSourceURL = taggedURL;
            }
            if (coverPath) {
                [[NSFileManager defaultManager] removeItemAtURL:[NSURL fileURLWithPath:coverPath] error:nil];
            }
        }

        dispatch_async(dispatch_get_main_queue(), ^{
            if (returnCode == RETURN_CODE_SUCCESS) {
                [self.hud hideAnimated:YES];
                BOOL isMoved = [[NSFileManager defaultManager] moveItemAtURL:finalSourceURL toURL:outputURL error:nil];
                if (finalSourceURL != destinationURL) {
                    [[NSFileManager defaultManager] removeItemAtURL:destinationURL error:nil];
                    if (!isMoved) {
                        [[NSFileManager defaultManager] removeItemAtURL:finalSourceURL error:nil];
                    }
                }

                if (isMoved) {
                    [[NSNotificationCenter defaultCenter] postNotificationName:@"ReloadDataNotification" object:nil];
                    self.hud = [MBProgressHUD showHUDAddedTo:[UIApplication sharedApplication].keyWindow animated:YES];
                    self.hud.mode = MBProgressHUDModeCustomView;
                    self.hud.label.text = LOC(@"DONE");
                    self.hud.label.numberOfLines = 0;

                    UIImageView *checkmarkImageView = [[UIImageView alloc] initWithImage:[self imageWithSystemIconNamed:@"checkmark"]];
                    checkmarkImageView.contentMode = UIViewContentModeScaleAspectFit;
                    self.hud.customView = checkmarkImageView;

                    [self.hud hideAnimated:YES afterDelay:3.0];
                }
            } else if (returnCode == RETURN_CODE_CANCEL) {
                [self.hud hideAnimated:YES];

                [[NSFileManager defaultManager] removeItemAtURL:destinationURL error:nil];
            } else {
                if (self.hud && self.hud.mode == MBProgressHUDModeAnnularDeterminate) {
                    self.hud.mode = MBProgressHUDModeCustomView;
                    self.hud.label.text = LOC(@"OOPS");
                    self.hud.label.numberOfLines = 0;

                    UIImageView *checkmarkImageView = [[UIImageView alloc] initWithImage:[self imageWithSystemIconNamed:@"xmark"]];
                    checkmarkImageView.contentMode = UIViewContentModeScaleAspectFit;
                    self.hud.customView = checkmarkImageView;

                    [self.hud hideAnimated:YES afterDelay:3.0];
                    [UIPasteboard generalPasteboard].string = [NSString stringWithFormat:@"Command execution failed with rc=%d and output=%@.\n", returnCode, [MobileFFmpegConfig getLastCommandOutput]];
                }

                [[NSFileManager defaultManager] removeItemAtURL:destinationURL error:nil];
            }
        });
    });
}

- (void)logCallback:(long)executionId :(int)level :(NSString*)message {
    dispatch_async(dispatch_get_main_queue(), ^{
        NSLog(@"%@", message);
    });
}

- (void)setActive {
    [MobileFFmpegConfig setLogDelegate:self];
    [MobileFFmpegConfig setStatisticsDelegate:self];
}

- (void)updateProgressDialog {
    if (statistics == nil) {
        return;
    }

    int timeInMilliseconds = [statistics getTime];
    if (timeInMilliseconds > 0) {
        double totalVideoDuration = self.duration;
        double timeInSeconds = timeInMilliseconds / 1000.0;
        double percentage = timeInSeconds / totalVideoDuration;

        if (self.hud && self.hud.mode == MBProgressHUDModeAnnularDeterminate) {
            self.hud.progress = percentage;
            self.hud.detailsLabel.text = [NSString stringWithFormat:@"%d%%", (int)(percentage * 100)];
            [self.hud.button setTitle:LOC(@"CANCEL") forState:UIControlStateNormal];
            [self.hud.button addTarget:self action:@selector(cancelDownloading:) forControlEvents:UIControlEventTouchUpInside];

            UIButton *cancelButton = [UIButton buttonWithType:UIButtonTypeSystem];
            [cancelButton setTag:998];
            UIImage *cancelImage = [[UIImage systemImageNamed:@"x.circle"] imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
            [cancelButton setImage:cancelImage forState:UIControlStateNormal];
            [cancelButton setTintColor:[[UIColor labelColor] colorWithAlphaComponent:0.7]];
            [cancelButton addTarget:self action:@selector(cancelHUD:) forControlEvents:UIControlEventTouchUpInside];

            UIView *buttonSuperview = self.hud.button.superview;
            if (![buttonSuperview viewWithTag:998]) {
                [buttonSuperview addSubview:cancelButton];

                cancelButton.translatesAutoresizingMaskIntoConstraints = NO;
                [NSLayoutConstraint activateConstraints:@[
                    [cancelButton.topAnchor constraintEqualToAnchor:buttonSuperview.topAnchor constant:5.0],
                    [cancelButton.leadingAnchor constraintEqualToAnchor:buttonSuperview.leadingAnchor constant:5.0],
                    [cancelButton.widthAnchor constraintEqualToConstant:17.0],
                    [cancelButton.heightAnchor constraintEqualToConstant:17.0]
                ]];
            }
        }
    }
}

- (void)cancelDownloading:(UIButton *)sender {
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        [MobileFFmpeg cancel];
    });
}

- (void)cancelHUD:(UIButton *)sender {
    [self.hud hideAnimated:YES];
}

- (void)downloadImage:(NSURL *)link {
    dispatch_async(dispatch_get_main_queue(), ^{
        NSData *imageData = [NSData dataWithContentsOfURL:link];
        UIImage *image = [UIImage imageWithData:imageData];

        if (image) UIImageWriteToSavedPhotosAlbum(image, nil, nil, nil);
        self.hud = [MBProgressHUD showHUDAddedTo:[UIApplication sharedApplication].keyWindow animated:YES];
        self.hud.mode = MBProgressHUDModeCustomView;
        self.hud.label.text = LOC(@"SAVED_TO_PHOTOS");

        UIImageView *checkmarkImageView = [[UIImageView alloc] initWithImage:[self imageWithSystemIconNamed:@"checkmark"]];
        checkmarkImageView.contentMode = UIViewContentModeScaleAspectFit;
        self.hud.customView = checkmarkImageView;

        [self.hud hideAnimated:YES afterDelay:2.0];
    });
}

- (UIImage *)imageWithSystemIconNamed:(NSString *)iconName {
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(36, 36)];
    UIImage *image = [renderer imageWithActions:^(UIGraphicsImageRendererContext * _Nonnull rendererContext) {
        UIImage *iconImage = [UIImage systemImageNamed:iconName];
        UIView *imageView = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 36, 36)];
        UIImageView *iconImageView = [[UIImageView alloc] initWithImage:iconImage];
        iconImageView.contentMode = UIViewContentModeScaleAspectFit;
        iconImageView.clipsToBounds = YES;
        iconImageView.tintColor = [[UIColor labelColor] colorWithAlphaComponent:0.7f];
        iconImageView.frame = imageView.bounds;

        [imageView addSubview:iconImageView];
        [imageView.layer renderInContext:rendererContext.CGContext];
    }];
    return image;
}

- (void)shareMedia:(NSURL *)mediaURL {
    UIActivityViewController *activityViewController = [[UIActivityViewController alloc] initWithActivityItems:@[mediaURL] applicationActivities:nil];
    activityViewController.excludedActivityTypes = @[UIActivityTypeAssignToContact, UIActivityTypePrint];

    [activityViewController setCompletionWithItemsHandler:^(NSString *activityType, BOOL completed, NSArray *returnedItems, NSError *activityError) {
        [[NSFileManager defaultManager] removeItemAtURL:mediaURL error:nil];
    }];

    UIViewController *rootViewController = [UIApplication sharedApplication].keyWindow.rootViewController;
    [rootViewController presentViewController:activityViewController animated:YES completion:nil];
}

@end