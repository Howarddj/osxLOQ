// osxLOQ Post-Install — runs from the USB stick's recovery after macOS has installed, before its first boot.
// A window over postinstall.sh (next to the app on the stick): shows the installed macOS, the internal OpenCore and the
// Wi-Fi card, stages the GPU drivers for the first boot and sets up Realtek Wi-Fi, then restarts.
// AppKit + Foundation only (recovery has no Swift runtime guarantee), x86_64 + arm64, macOS 15+.
//
//   "osxLOQ Post-Install" --wifi-config install|check CONFIG   edit/check an OpenCore config.plist for AirPort_RTW89
//                                                                (the same changes as the driver's efi/configure.py)
//   "osxLOQ Post-Install" --selftest                            print what the window would show, then exit
#import <AppKit/AppKit.h>
#include <unistd.h>

// ================================================================================================ Wi-Fi config edit
// A port of AirPort_RTW89 v0.7.1 efi/configure.py install() (without --broadtek); CI compares it with the Python.
static NSString *const kMinKernel = @"23.0.0";
static NSString *const kGUID = @"7C436110-AB2A-4BBB-A880-FE41995C9F82";
static NSString *const kBlockID = @"com.apple.iokit.IOSkywalkFamily";
static NSString *const kFront = @"AirPort_RTW89.kext/Contents/PlugIns/AirPortRTW89Front.kext";
static NSString *const kNestedBridge = @"AirPort_RTW89.kext/Contents/PlugIns/OwlyAirLinkBridge.kext";
static NSString *const kOldFront = @"AirPortRTW89Front.kext";
static NSString *const kBrcm = @"IO80211FamilyLegacy.kext/Contents/PlugIns/AirPortBrcmNIC.kext";

static NSArray<NSArray<NSString *> *> *WifiGroup(void) {   // bundle, executable, comment — in load order after Lilu
    return @[@[@"OwlyAirLinkBridge.kext", @"OwlyAirLinkBridge", @"Wi-Fi: AirDrop event bridge (RTLAirLink, Lilu plugin)"],
             @[@"IOSkywalkFamily.kext", @"IOSkywalkFamily", @"Wi-Fi: IOSkywalkFamily from Ventura"],
             @[@"IO80211FamilyLegacy.kext", @"IO80211FamilyLegacy", @"Wi-Fi: IO80211Family from Ventura"],
             @[@"AMFIPass.kext", @"AMFIPass", @"Wi-Fi: AMFIPass"],
             @[@"AirPort_RTW89.kext", @"AirPort_RTW89", @"Wi-Fi: rtw89 driver (AirPort_RTW89)"],
             @[kFront, @"AirPortRTW89Front", @"Wi-Fi: rtw89 front (AirPort_RTW89)"]];
}

static int WifiConfig(NSString *mode, NSString *path) {
    NSData *data = [NSData dataWithContentsOfFile:path];
    if (!data) { fprintf(stderr, "cannot read %s\n", path.UTF8String); return 1; }
    NSError *err = nil; NSPropertyListFormat fmt = 0;
    NSMutableDictionary *cfg = [NSPropertyListSerialization propertyListWithData:data
        options:NSPropertyListMutableContainersAndLeaves format:&fmt error:&err];
    if (![cfg isKindOfClass:NSMutableDictionary.class]) { fprintf(stderr, "not a plist: %s\n", err.localizedDescription.UTF8String); return 1; }
    NSMutableDictionary *kernel = cfg[@"Kernel"];
    NSMutableArray *add = kernel[@"Add"], *block = kernel[@"Block"];
    if (![add isKindOfClass:NSMutableArray.class]) { fprintf(stderr, "no Kernel -> Add\n"); return 1; }
    if (![block isKindOfClass:NSMutableArray.class]) { block = [NSMutableArray array]; kernel[@"Block"] = block; }
    NSMutableArray<NSString *> *changes = [NSMutableArray array];
    NSArray *paths = [add valueForKey:@"BundlePath"];
    if (![paths containsObject:@"Lilu.kext"]) { fprintf(stderr, "Lilu.kext is not in Kernel -> Add; AMFIPass needs it\n"); return 1; }

    if ([mode isEqualToString:@"check"]) {          // exit 0 when everything install() would do is already there
        BOOL ok = YES;
        for (NSArray *g in WifiGroup()) {
            NSUInteger i = [paths indexOfObject:g[0]];
            if (i == NSNotFound || ![add[i][@"Enabled"] boolValue]) { printf("missing or off: %s\n", [g[0] UTF8String]); ok = NO; }
        }
        BOOL blk = NO;
        for (NSDictionary *b in block) if ([b[@"Identifier"] isEqual:kBlockID] && [b[@"Enabled"] boolValue]) blk = YES;
        if (!blk) { printf("missing: Kernel -> Block %s\n", kBlockID.UTF8String); ok = NO; }
        printf(ok ? "AirPort_RTW89 is set up\n" : "AirPort_RTW89 is not (fully) set up\n");
        return ok ? 0 : 3;
    }
    if (![mode isEqualToString:@"install"]) { fprintf(stderr, "mode must be install or check\n"); return 2; }

    NSMutableArray *ours = [NSMutableArray array];
    for (NSArray *g in WifiGroup()) {
        NSUInteger i = [paths indexOfObject:g[0]];
        NSMutableDictionary *e;
        if (i != NSNotFound) {
            e = add[i];
            if (![e[@"Enabled"] boolValue]) { e[@"Enabled"] = @YES; [changes addObject:[@"switched on " stringByAppendingString:g[0]]]; }
        } else {
            e = [@{@"Arch": @"x86_64", @"BundlePath": g[0], @"Comment": g[2], @"Enabled": @YES,
                   @"ExecutablePath": [@"Contents/MacOS/" stringByAppendingString:g[1]], @"MaxKernel": @"",
                   @"MinKernel": kMinKernel, @"PlistPath": @"Contents/Info.plist"} mutableCopy];
            [changes addObject:[@"Kernel -> Add: " stringByAppendingString:g[0]]];
        }
        [ours addObject:e];
    }
    NSArray *oldOrder = [add valueForKey:@"BundlePath"];
    NSMutableArray *rest = [NSMutableArray array];
    for (id e in add) { BOOL mine = NO; for (id o in ours) if (o == e) mine = YES; if (!mine) [rest addObject:e]; }
    NSUInteger lilu = [[rest valueForKey:@"BundlePath"] indexOfObject:@"Lilu.kext"];
    NSMutableArray *neu = [[rest subarrayWithRange:NSMakeRange(0, lilu + 1)] mutableCopy];
    [neu addObjectsFromArray:ours];
    [neu addObjectsFromArray:[rest subarrayWithRange:NSMakeRange(lilu + 1, rest.count - lilu - 1)]];
    [add setArray:neu];
    NSMutableArray *newOrder = [NSMutableArray array];
    for (NSDictionary *e in add) if ([oldOrder containsObject:e[@"BundlePath"]]) [newOrder addObject:e[@"BundlePath"]];
    if (![newOrder isEqualToArray:oldOrder]) [changes addObject:@"Kernel -> Add order: Lilu, OwlyAirLinkBridge.kext, IOSkywalkFamily.kext, IO80211FamilyLegacy.kext, AMFIPass.kext, AirPort_RTW89.kext, AirPortRTW89Front.kext"];
    for (NSMutableDictionary *e in add) {
        NSString *b = e[@"BundlePath"];
        if (([b isEqual:kNestedBridge] || [b isEqual:kOldFront] || [b isEqual:kBrcm]) && [e[@"Enabled"] boolValue]) {
            e[@"Enabled"] = @NO; [changes addObject:[@"switched off " stringByAppendingString:b]];
        }
    }
    BOOL found = NO;
    for (NSMutableDictionary *b in block) if ([b[@"Identifier"] isEqual:kBlockID]) {
        found = YES;
        if (![b[@"Enabled"] boolValue]) { b[@"Enabled"] = @YES; [changes addObject:@"switched on the block of com.apple.iokit.IOSkywalkFamily"]; }
        break;
    }
    if (!found) {
        [block addObject:[@{@"Arch": @"x86_64", @"Comment": @"Wi-Fi: Apple's IOSkywalkFamily makes way for Ventura's",
                            @"Enabled": @YES, @"Identifier": kBlockID, @"MaxKernel": @"", @"MinKernel": kMinKernel,
                            @"Strategy": @"Exclude"} mutableCopy]];
        [changes addObject:@"Kernel -> Block: com.apple.iokit.IOSkywalkFamily"];
    }
    NSMutableDictionary *nv = cfg[@"NVRAM"][@"Add"][kGUID];
    if ([nv isKindOfClass:NSMutableDictionary.class] && [nv[@"boot-args"] isKindOfClass:NSString.class]) {
        NSArray *args = [nv[@"boot-args"] componentsSeparatedByCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
        NSMutableArray *kept = [NSMutableArray array];
        for (NSString *a in args) {
            if (!a.length) continue;
            NSString *name = [a componentsSeparatedByString:@"="][0];
            if (![@[@"-broadtekp2poff", @"-owlyeb1", @"owlyebstage"] containsObject:name]) [kept addObject:a];
        }
        [kept addObject:@"-broadtekp2poff"];
        NSString *joined = [kept componentsJoinedByString:@" "];
        NSString *before = [[args filteredArrayUsingPredicate:[NSPredicate predicateWithFormat:@"length > 0"]] componentsJoinedByString:@" "];
        if (![joined isEqualToString:before]) { nv[@"boot-args"] = joined; [changes addObject:[@"boot-args: " stringByAppendingString:joined]]; }
    } else {
        printf("note: no boot-args in NVRAM -> Add -> %s; add -broadtekp2poff by hand for AirDrop\n", kGUID.UTF8String);
    }
    NSString *sbm = cfg[@"Misc"][@"Security"][@"SecureBootModel"];
    if (![sbm isEqual:@"Disabled"]) printf("note: Misc -> Security -> SecureBootModel is %s; the old Wi-Fi stack needs Disabled\n", sbm.UTF8String ?: "unset");

    NSData *out = [NSPropertyListSerialization dataWithPropertyList:cfg format:NSPropertyListXMLFormat_v1_0 options:0 error:&err];
    if (!out || ![out writeToFile:path options:NSDataWritingAtomic error:&err]) { fprintf(stderr, "write failed: %s\n", err.localizedDescription.UTF8String); return 1; }
    for (NSString *c in changes) printf("  %s\n", c.UTF8String);
    if (!changes.count) printf("  nothing to change\n");
    return 0;
}

// ================================================================================================ window
@interface AppDelegate : NSObject <NSApplicationDelegate>
@property (strong) NSWindow *window;
@property (strong) NSPopUpButton *targets;
@property (strong) NSTextField *targetInfo, *espInfo, *cardInfo, *bundleInfo, *status;
@property (strong) NSButton *gpuBox, *wifiBox, *prepareButton, *recheckButton, *restartButton;
@property (strong) NSTextView *log;
@property (copy) NSString *script;
@property (strong) NSMutableArray<NSArray<NSString *> *> *found;   // target lines, split at |
@property (copy) NSString *card, *esp, *bundle;
@property (strong) NSTask *task;
@end

static NSTextField *Label(NSString *s, CGFloat size, BOOL bold, BOOL secondary) {
    NSTextField *t = [NSTextField wrappingLabelWithString:s];
    t.font = bold ? [NSFont boldSystemFontOfSize:size] : [NSFont systemFontOfSize:size];
    if (secondary) t.textColor = NSColor.secondaryLabelColor;
    t.selectable = YES;
    return t;
}

static NSString *ScriptPath(void) {
    NSString *app = NSBundle.mainBundle.bundlePath;
    NSString *beside = [[app stringByDeletingLastPathComponent] stringByAppendingPathComponent:@"postinstall.sh"];
    if ([NSFileManager.defaultManager fileExistsAtPath:beside]) return beside;
    return [NSBundle.mainBundle pathForResource:@"postinstall" ofType:@"sh"];
}

static NSString *RunSync(NSArray<NSString *> *args) {
    NSTask *t = [NSTask new]; t.launchPath = @"/bin/bash"; t.arguments = args;
    NSPipe *p = [NSPipe pipe]; t.standardOutput = p; t.standardError = p;
    @try { [t launch]; } @catch (NSException *e) { return @""; }
    NSData *d = [p.fileHandleForReading readDataToEndOfFile]; [t waitUntilExit];
    return [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding] ?: @"";
}

@implementation AppDelegate
- (void)applicationDidFinishLaunching:(NSNotification *)n {
    self.script = ScriptPath();
    NSWindow *w = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 760, 640)
        styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskMiniaturizable | NSWindowStyleMaskResizable
        backing:NSBackingStoreBuffered defer:NO];
    w.title = @"osxLOQ Post-Install"; w.minSize = NSMakeSize(640, 520); self.window = w;

    NSStackView *v = [NSStackView stackViewWithViews:@[]];
    v.orientation = NSUserInterfaceLayoutOrientationVertical; v.alignment = NSLayoutAttributeLeading; v.spacing = 10;
    v.edgeInsets = NSEdgeInsetsMake(20, 22, 18, 22); v.translatesAutoresizingMaskIntoConstraints = NO;
    [v addArrangedSubview:Label(@"Finish setting up macOS on this laptop", 20, YES, NO)];
    [v addArrangedSubview:Label(@"Run this after the installer has finished (OpenCore shows only “Macintosh HD”, no “macOS Installer”) and before macOS starts for the first time. It stages the Radeon 780M + RTX 4060 drivers to install themselves at the first boot, and sets up the Realtek Wi-Fi in your internal OpenCore.", 12, NO, YES)];

    [v addArrangedSubview:Label(@"Installed macOS", 13, YES, NO)];
    self.targets = [NSPopUpButton new]; self.targets.target = self; self.targets.action = @selector(targetChanged:);
    [v addArrangedSubview:self.targets];
    self.targetInfo = Label(@"", 12, NO, YES); [v addArrangedSubview:self.targetInfo];

    [v addArrangedSubview:Label(@"Internal OpenCore and Wi-Fi", 13, YES, NO)];
    self.espInfo = Label(@"", 12, NO, YES); self.cardInfo = Label(@"", 12, NO, YES); self.bundleInfo = Label(@"", 12, NO, YES);
    [v addArrangedSubview:self.espInfo]; [v addArrangedSubview:self.cardInfo]; [v addArrangedSubview:self.bundleInfo];

    self.gpuBox = [NSButton checkboxWithTitle:@"Install the 780M + RTX 4060 drivers at the first boot (then one automatic restart)" target:nil action:nil];
    self.wifiBox = [NSButton checkboxWithTitle:@"Set up the Realtek Wi-Fi (AirPort_RTW89 0.7.1) in the internal OpenCore" target:nil action:nil];
    self.gpuBox.state = NSControlStateValueOn;
    [v addArrangedSubview:self.gpuBox]; [v addArrangedSubview:self.wifiBox];

    self.recheckButton = [NSButton buttonWithTitle:@"Check again" target:self action:@selector(detect:)];
    self.prepareButton = [NSButton buttonWithTitle:@"Prepare first boot" target:self action:@selector(prepare:)];
    self.prepareButton.keyEquivalent = @"\r";
    self.restartButton = [NSButton buttonWithTitle:@"Restart" target:self action:@selector(restart:)];
    self.restartButton.enabled = NO;
    self.status = Label(@"", 12, NO, YES);
    NSStackView *buttons = [NSStackView stackViewWithViews:@[self.prepareButton, self.recheckButton, self.restartButton, self.status]];
    buttons.spacing = 8; [v addArrangedSubview:buttons];

    NSScrollView *sv = [NSTextView scrollableTextView];
    self.log = sv.documentView; self.log.editable = NO;
    self.log.font = [NSFont monospacedSystemFontOfSize:11 weight:NSFontWeightRegular];
    self.log.textContainerInset = NSMakeSize(6, 6);
    sv.translatesAutoresizingMaskIntoConstraints = NO; sv.borderType = NSBezelBorder;
    [v addArrangedSubview:sv];
    [v setHuggingPriority:NSLayoutPriorityDefaultLow forOrientation:NSLayoutConstraintOrientationVertical];

    [w.contentView addSubview:v];
    [NSLayoutConstraint activateConstraints:@[
        [v.leadingAnchor constraintEqualToAnchor:w.contentView.leadingAnchor], [v.trailingAnchor constraintEqualToAnchor:w.contentView.trailingAnchor],
        [v.topAnchor constraintEqualToAnchor:w.contentView.topAnchor], [v.bottomAnchor constraintEqualToAnchor:w.contentView.bottomAnchor],
        [sv.leadingAnchor constraintEqualToAnchor:v.leadingAnchor constant:22], [sv.trailingAnchor constraintEqualToAnchor:v.trailingAnchor constant:-22],
        [sv.heightAnchor constraintGreaterThanOrEqualToConstant:150]]];
    for (NSView *x in v.arrangedSubviews) if (x != sv && [x isKindOfClass:NSTextField.class])
        [x.widthAnchor constraintLessThanOrEqualToAnchor:v.widthAnchor constant:-44].active = YES;

    [w center]; [w makeKeyAndOrderFront:nil]; [NSApp activateIgnoringOtherApps:YES];
    if (geteuid() != 0) [self append:@"Not running as root: preparing asks for an administrator password. In the USB stick's recovery it runs as root.\n"];
    if (!self.script) [self append:@"✗ postinstall.sh is not next to the app or inside it.\n"];
    [self detect:nil];
}

- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication *)a { return YES; }

- (void)append:(NSString *)s {
    NSDictionary *attrs = @{NSFontAttributeName: self.log.font, NSForegroundColorAttributeName: NSColor.textColor};
    [self.log.textStorage appendAttributedString:[[NSAttributedString alloc] initWithString:s attributes:attrs]];
    [self.log scrollToEndOfDocument:nil];
}

- (void)detect:(id)sender {
    self.status.stringValue = @"Checking…";
    NSString *script = self.script;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSString *out = script ? RunSync(@[script, @"--detect"]) : @"";
        dispatch_async(dispatch_get_main_queue(), ^{ [self showDetect:out]; });
    });
}

- (void)showDetect:(NSString *)out {
    self.found = [NSMutableArray array]; self.card = @"none"; self.esp = @""; self.bundle = @"?";
    NSString *version = @"?";
    for (NSString *line in [out componentsSeparatedByString:@"\n"]) {
        NSRange r = [line rangeOfString:@"="]; if (r.location == NSNotFound) continue;
        NSString *k = [line substringToIndex:r.location], *val = [line substringFromIndex:r.location + 1];
        if ([k isEqual:@"target"]) [self.found addObject:[val componentsSeparatedByString:@"|"]];
        else if ([k isEqual:@"card"]) self.card = val;
        else if ([k isEqual:@"esp"]) self.esp = val;
        else if ([k isEqual:@"bundle"]) self.bundle = val;
        else if ([k isEqual:@"version"]) version = val;
    }
    [self.targets removeAllItems];
    for (NSArray *t in self.found) [self.targets addItemWithTitle:[NSString stringWithFormat:@"%@ — macOS %@ (%@)", [t[0] lastPathComponent], t[1], t[2]]];
    if (!self.found.count) [self.targets addItemWithTitle:@"No installed macOS found"];
    // prefer the first ready one
    for (NSUInteger i = 0; i < self.found.count; i++) if ([self.found[i].lastObject isEqual:@"ready"]) { [self.targets selectItemAtIndex:i]; break; }
    [self targetChanged:nil];

    NSArray *e = [self.esp componentsSeparatedByString:@"|"];
    NSString *wifi = @"absent", *phx = @"absent", *sbm = @"?";
    for (NSString *p in e) {
        if ([p hasPrefix:@"phxbringup="]) phx = [p substringFromIndex:11];
        if ([p hasPrefix:@"wifi="]) wifi = [p substringFromIndex:5];
        if ([p hasPrefix:@"securebootmodel="]) sbm = [p substringFromIndex:16];
    }
    BOOL haveESP = e.count > 1 && [e[1] length] > 0;
    self.espInfo.stringValue = haveESP
        ? [NSString stringWithFormat:@"Internal OpenCore: %@ (%@) — PhxBringup %@, AirPort_RTW89 %@, SecureBootModel %@", e[1], e[0], phx, wifi, sbm]
        : @"Internal OpenCore: not found (the first boot must still go through an OpenCore with PhxBringup enabled)";
    BOOL rtw = ![self.card isEqual:@"none"];
    self.cardInfo.stringValue = rtw ? [NSString stringWithFormat:@"Wi-Fi card: Realtek rtw89 (%@) — AirPort_RTW89 drives it", self.card]
                                    : @"Wi-Fi card: no Realtek rtw89 card found";
    self.bundleInfo.stringValue = [NSString stringWithFormat:@"osxLOQ folder on the stick: %@ (%@)",
                                   [self.bundle isEqual:@"yes"] ? @"complete" : self.bundle, version];
    self.wifiBox.enabled = rtw && haveESP;
    self.wifiBox.state = (rtw && haveESP && ![wifi isEqual:@"ready"]) ? NSControlStateValueOn : NSControlStateValueOff;
    if (rtw && [wifi isEqual:@"ready"]) self.wifiBox.title = @"Realtek Wi-Fi is already set up in the internal OpenCore";
    self.status.stringValue = @"";
    [self updatePrepare];
}

- (NSArray<NSString *> *)selected {
    NSInteger i = self.targets.indexOfSelectedItem;
    return (i >= 0 && i < (NSInteger)self.found.count) ? self.found[i] : nil;
}

- (void)targetChanged:(id)sender {
    NSArray *t = [self selected];
    self.targetInfo.stringValue = t ? [NSString stringWithFormat:@"Data volume: %@ — %@", [t[3] length] ? t[3] : @"none", t[4]]
                                    : @"Install macOS first, from this stick (INSTALL-FROM-RECOVERY.txt).";
    [self updatePrepare];
}

- (void)updatePrepare {
    NSArray *t = [self selected];
    self.prepareButton.enabled = t && [t.lastObject isEqual:@"ready"] && [self.bundle isEqual:@"yes"] && !self.task;
}

- (void)prepare:(id)sender {
    NSArray *t = [self selected]; if (!t) return;
    NSMutableArray *args = [@[self.script, @"--yes", @"--target", t[0],
                              @"--gpu", self.gpuBox.state == NSControlStateValueOn ? @"yes" : @"no",
                              @"--wifi", (self.wifiBox.enabled && self.wifiBox.state == NSControlStateValueOn) ? @"yes" : @"no"] mutableCopy];
    self.prepareButton.enabled = NO; self.recheckButton.enabled = NO; self.status.stringValue = @"Working…";
    if (geteuid() != 0) {                       // a running Mac rather than recovery: ask for an admin password
        NSMutableArray *q = [NSMutableArray array];
        for (NSString *a in args) [q addObject:[NSString stringWithFormat:@"'%@'", [a stringByReplacingOccurrencesOfString:@"'" withString:@"'\\''"]]];
        NSString *cmd = [@"/bin/bash " stringByAppendingString:[q componentsJoinedByString:@" "]];
        NSString *as = [NSString stringWithFormat:@"do shell script \"%@ 2>&1\" with administrator privileges",
                        [[cmd stringByReplacingOccurrencesOfString:@"\\" withString:@"\\\\"] stringByReplacingOccurrencesOfString:@"\"" withString:@"\\\""]];
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            NSDictionary *err = nil;
            NSAppleEventDescriptor *r = [[[NSAppleScript alloc] initWithSource:as] executeAndReturnError:&err];
            dispatch_async(dispatch_get_main_queue(), ^{
                [self append:r.stringValue ?: [NSString stringWithFormat:@"%@\n", err[NSAppleScriptErrorMessage] ?: @"failed"]];
                [self append:@"\n"]; [self finished:r != nil];
            });
        });
        return;
    }
    NSTask *task = [NSTask new]; task.launchPath = @"/bin/bash"; task.arguments = args;
    NSPipe *p = [NSPipe pipe]; task.standardOutput = p; task.standardError = p;
    p.fileHandleForReading.readabilityHandler = ^(NSFileHandle *h) {
        NSData *d = h.availableData; if (!d.length) return;
        NSString *s = [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding] ?: @"";
        dispatch_async(dispatch_get_main_queue(), ^{ [self append:s]; });
    };
    task.terminationHandler = ^(NSTask *tk) {
        dispatch_async(dispatch_get_main_queue(), ^{
            p.fileHandleForReading.readabilityHandler = nil;
            self.task = nil; [self finished:tk.terminationStatus == 0];
        });
    };
    self.task = task;
    @try { [task launch]; } @catch (NSException *e) { self.task = nil; [self append:@"✗ could not start postinstall.sh\n"]; [self finished:NO]; }
}

- (void)finished:(BOOL)ok {
    self.recheckButton.enabled = YES;
    self.status.stringValue = ok ? @"Done: restart and boot Macintosh HD through your internal OpenCore." : @"Stopped: see the log above. Nothing after the failed step was changed.";
    self.restartButton.enabled = ok;
    [self updatePrepare];
    if (ok) self.restartButton.keyEquivalent = @"\r";
}

- (void)restart:(id)sender {
    NSAlert *a = [NSAlert new];
    a.messageText = @"Restart now?";
    a.informativeText = @"In the OpenCore picker, choose Macintosh HD from your INTERNAL OpenCore (this stick's OpenCore keeps PhxBringup off). The first boot installs the GPU drivers and restarts once by itself; wait for that before Setup Assistant.";
    [a addButtonWithTitle:@"Restart"]; [a addButtonWithTitle:@"Cancel"];
    if ([a runModal] != NSAlertFirstButtonReturn) return;
    if (geteuid() == 0) { sync(); [NSTask launchedTaskWithLaunchPath:@"/sbin/reboot" arguments:@[]]; }
    else [[[NSAppleScript alloc] initWithSource:@"tell application \"System Events\" to restart"] executeAndReturnError:nil];
}
@end

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        if (argc >= 4 && !strcmp(argv[1], "--wifi-config"))
            return WifiConfig([NSString stringWithUTF8String:argv[2]], [NSString stringWithUTF8String:argv[3]]);
        if (argc >= 2 && !strcmp(argv[1], "--selftest")) {          // no window: what detection finds
            NSString *s = ScriptPath();
            printf("script: %s\n%s", s ? s.UTF8String : "(none)", s ? RunSync(@[s, @"--detect"]).UTF8String : "");
            return s ? 0 : 1;
        }
        NSApplication *app = [NSApplication sharedApplication];
        AppDelegate *d = [AppDelegate new]; app.delegate = d;
        [app setActivationPolicy:NSApplicationActivationPolicyRegular];
        NSMenu *bar = [NSMenu new]; NSMenuItem *item = [NSMenuItem new]; [bar addItem:item];
        NSMenu *m = [NSMenu new];
        [m addItemWithTitle:@"Quit osxLOQ Post-Install" action:@selector(terminate:) keyEquivalent:@"q"];
        item.submenu = m; app.mainMenu = bar;
        [app run];
    }
    return 0;
}
