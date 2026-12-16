#import <Cocoa/Cocoa.h>
#import <fcntl.h>
#import <sys/stat.h>
#import <unistd.h>
#import <sys/sysctl.h>
#import <CoreServices/CoreServices.h>

static NSString *const agent = @"com.apple.accessibility.AXVisualSupportAgent";
static NSString *const key = @"trackedApplications";
static NSString *const backup = @"BarFoldOriginalEntryV2";
static NSString *domain;
static NSString *problem;
static id decode(NSData *data) {
    return data ? [NSPropertyListSerialization propertyListWithData:data options:0 format:nil error:nil] : nil;
}
static NSData *encode(id obj) {
    return [NSPropertyListSerialization dataWithPropertyList:obj format:NSPropertyListBinaryFormat_v1_0 options:0 error:nil];
}
static NSData *run(NSArray *args) {
    NSTask *task = [NSTask new];
    task.executableURL = [NSURL fileURLWithPath:@"/usr/bin/defaults"];
    task.arguments = args;
    NSPipe *pipe = [NSPipe pipe]; task.standardOutput = pipe;
    dispatch_semaphore_t finished=dispatch_semaphore_create(0);
    task.terminationHandler=^(NSTask *ended){ dispatch_semaphore_signal(finished); };
    if (![task launchAndReturnError:nil]) return nil;
    NSData *result = [pipe.fileHandleForReading readDataToEndOfFile];
    dispatch_semaphore_wait(finished, DISPATCH_TIME_FOREVER);
    return task.terminationStatus == 0 ? result : nil;
}
// Reject unknown shapes and duplicate owners. Never treat an unreadable list as empty.
static NSInteger indexFor(NSArray *list) {
    if (![list isKindOfClass:NSArray.class] || list.count%2) return -2;
    NSInteger found = -1;
    for (NSInteger i=0; i<list.count; i+=2) {
        if (![list[i] isKindOfClass:NSDictionary.class] ||
            ![list[i+1] isKindOfClass:NSDictionary.class]) return -2;
        id owner = list[i][@"bundle"];
        if (!owner) continue;
        if (![owner isKindOfClass:NSDictionary.class] || ![owner[@"_0"] isKindOfClass:NSString.class]) return -2;
        if (![owner[@"_0"] isEqual:agent]) continue;
        if (found >= 0 || ![list[i+1][@"isAllowed"] isKindOfClass:NSNumber.class]) return -2;
        found = i;
    }
    return found;
}
static NSArray *entry(NSArray *list) {
    NSInteger i = indexFor(list);
    if (i == -2) return nil;
    return i<0 ? @[] : [list subarrayWithRange:NSMakeRange(i,2)];
}
static NSArray *edited(NSArray *list, NSNumber *allow, NSArray *original) {
    NSInteger i = indexFor(list);
    if (i == -2) return nil;
    NSMutableArray *out = list.mutableCopy;
    if (!allow) {
        if (!original || (original.count && (original.count!=2 || indexFor(original)!=0))) return nil;
        if (i>=0) [out removeObjectsInRange:NSMakeRange(i,2)];
        if (original.count) [out insertObjects:original atIndexes:[NSIndexSet indexSetWithIndexesInRange:NSMakeRange(i<0?list.count:i,2)]];
    } else if (i<0) {
        NSDictionary *location = @{@"bundle":@{@"_0":agent}};
        [out addObjectsFromArray:@[location,@{@"location":location,@"menuItemLocations":@[location],@"isAllowed":allow}]];
    } else {
        NSMutableDictionary *value = [list[i+1] mutableCopy];
        value[@"isAllowed"] = allow; out[i+1] = value;
    }
    return out;
}
// Check only the existing target. Never create, truncate or edit it directly.
// This is a preflight, not a test for the scope of the macOS privacy grant.
static BOOL fileReady(void) {
    NSString *path=[domain stringByAppendingPathExtension:@"plist"];
    int fd=open(path.fileSystemRepresentation,O_RDWR|O_NOFOLLOW|O_NONBLOCK|O_CLOEXEC);
    if (fd<0) {
        problem=[NSString stringWithFormat:@"Cannot open the Control Center preferences file for reading and writing (%s). Check folder access in Privacy & Security. See README.",strerror(errno)];
        return NO;
    }
    struct stat info;
    BOOL ok=fstat(fd,&info)==0 && S_ISREG(info.st_mode) && info.st_uid==geteuid() && info.st_nlink==1;
    close(fd);
    if (!ok) problem=@"Expected a regular preferences file owned by this user with one link.";
    return ok;
}
static NSArray *readList(void) {
    if (!fileReady()) return nil;
    problem = @"Cannot read Control Center. Allow access if prompted, then retry. See README for details.";
    id dict = decode(run(@[@"export",domain,@"-"]));
    if (![dict isKindOfClass:NSDictionary.class] || ![dict count]) return nil;
    problem = @"Unrecognized Control Center settings. No new changes made.";
    if (![dict[key] isKindOfClass:NSData.class]) return nil;
    NSArray *list = decode(dict[key]);
    return indexFor(list)==-2 ? nil : list;
}
static BOOL writeList(NSArray *old, NSArray *next) {
    if (!old || !next) return NO;
    if ([old isEqual:next]) return YES;
    NSData *bytes = encode(next);
    if (!bytes.length || bytes.length>90000) {problem=@"Unexpected menu bar data size."; return NO;}
    NSMutableString *hex = [NSMutableString string];
    const unsigned char *p = bytes.bytes;
    for (NSUInteger i=0;i<bytes.length;i++) [hex appendFormat:@"%02x",p[i]];
    NSArray *current = readList();
    if (!current) return NO;
    if (![old isEqual:current]) {problem=@"Menu bar settings changed. Please retry."; return NO;}
    if (!run(@[@"write",domain,key,@"-data",hex])) {problem=@"Control Center denied the update."; return NO;}
    NSArray *verify = readList();
    if (!verify) return NO;
    if (![entry(verify) isEqual:entry(next)]) {problem=@"macOS did not retain the requested setting."; return NO;}
    return YES;
}
static NSUserDefaults *isolated;
static NSUserDefaults *prefs(void) { return isolated ?: NSUserDefaults.standardUserDefaults; }
static BOOL enableIndicator(void) {
    NSArray *current=readList();
    if (!current || !writeList(current,edited(current,@YES,nil))) return NO;
    NSArray *verified=readList();
    NSInteger i=verified ? indexFor(verified) : -1;
    if (i<0 || ![verified[i+1][@"isAllowed"] boolValue]) {
        problem=@"Could not verify the indicator setting.";
        return NO;
    }
    [prefs() removeObjectForKey:backup];
    [prefs() synchronize];
    NSLog(@"BarFold: indicator enabled and preference verified");
    return YES;
}

static const NSTimeInterval loginQuiet = 5.0;
static const NSTimeInterval wakeDelay = 0.100;
static const NSTimeInterval manualDelay = 1.5;
static const NSTimeInterval settleDelay = 0.500;
static BOOL dryRun;
static BOOL testMode;
#include "FolderAccess.h"

static BOOL loginLaunch(NSAppleEventDescriptor *event) {
    if (![event isKindOfClass:NSAppleEventDescriptor.class] || event.eventID != kAEOpenApplication) return NO;
    NSAppleEventDescriptor *reason=[event paramDescriptorForKeyword:keyAEPropData];
    return reason.enumCodeValue==keyAELaunchedAsLogInItem ||
           [event paramDescriptorForKeyword:keyAELaunchedAsLogInItem]!=nil;
}

// The live stream cannot replay an item registered before BarFold launched.
static pid_t currentPID(NSString *bundle) {
    return [NSRunningApplication runningApplicationsWithBundleIdentifier:bundle].firstObject.processIdentifier;
}
#include "Visibility.h"
static BOOL registeredEarlier(pid_t owner, pid_t client) {
    if (owner<=0 || client<=0) return NO;
    char uuid[64]={0}; size_t size=sizeof(uuid);
    if (sysctlbyname("kern.bootsessionuuid",uuid,&size,NULL,0)) return NO;
    NSString *boot=[NSString stringWithUTF8String:uuid];
    NSString *predicate=[NSString stringWithFormat:@"processID == %d AND process == 'MenuBarAgent' AND eventMessage CONTAINS '%@>:%d]' AND eventMessage CONTAINS 'Registered new scene' AND eventMessage CONTAINS 'com.apple.appkit.status-items:'",owner,agent,client];
    NSTask *query=[NSTask new];
    query.executableURL=[NSURL fileURLWithPath:@"/usr/bin/log"];
    query.arguments=@[@"show",@"--last",@"15m",@"--style",@"ndjson",@"--predicate",predicate];
    NSPipe *pipe=[NSPipe pipe]; query.standardOutput=pipe;
    if (![query launchAndReturnError:nil]) return NO;
    NSData *data=[pipe.fileHandleForReading readDataToEndOfFile];
    [query waitUntilExit];
    if (query.terminationStatus) return NO;
    NSString *records=[[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    for (NSString *line in [records componentsSeparatedByString:@"\n"]) {
        if (!line.length) continue;
        id row=[NSJSONSerialization JSONObjectWithData:[line dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil];
        if ([row isKindOfClass:NSDictionary.class] && [row[@"bootUUID"] isEqual:boot] &&
            [row[@"processID"] intValue]==owner) return YES;
    }
    return NO;
}

#import "Recovery.h"

@interface BarFold : NSObject <NSApplicationDelegate>
@end
@implementation BarFold {
    NSTimer *pending;
    NSUInteger attempts;
    BOOL stopping;
    NSUInteger completions;
    NSTask *stream;
    NSFileHandle *pipeReader;
    NSMutableData *partial;
    BOOL waiting;
    BOOL loginPending;
    BOOL loginCheck;
    NSUInteger recoveryEpoch;
    NSUInteger wakePass;
    NSUInteger verificationID;
    pid_t wakePID;
    uint64_t wakeIdentity;
    uint64_t watchedInstance;
    BOOL recovering;
    pid_t loginOwner;
    pid_t simulatedOwner;
    BOOL loginAtWillFinish;
    BOOL locked;
    BOOL wakeHandled;
    NSString *lastScene;
    BOOL probe;
    NSAlert *controls;
    BOOL activeSession, quitChecked;

}
- (void)report:(NSString *)message {
    NSLog(@"BarFold: %@",message);
}
- (void)schedule:(double)delay action:(void (^)(void))action {
    [pending invalidate];
    pending=[NSTimer timerWithTimeInterval:delay repeats:NO block:^(NSTimer *timer) {
        if (self->stopping || timer!=self->pending) return;
        self->pending=nil;
        action();
    }];
    [NSRunLoop.mainRunLoop addTimer:pending forMode:NSRunLoopCommonModes];
}
- (void)cancelRecovery {
    ++recoveryEpoch;
    ++verificationID; wakePass=0;
    watchedInstance=0;
    recovering=NO;
}
- (void)awaitReplacement:(pid_t)old epoch:(NSUInteger)epoch remaining:(int)remaining {
    if (!remaining || stopping || epoch!=recoveryEpoch || !recovering) return;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,NSEC_PER_SEC),dispatch_get_main_queue(),^{
        if (epoch!=self->recoveryEpoch || self->stopping || !self->recovering) return;
        pid_t next=currentPID(hostID);
        uint64_t ident=next!=old ? hostIdentity(next) : 0;
        if (!ident) { [self awaitReplacement:old epoch:epoch remaining:remaining-1]; return; }
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,5*NSEC_PER_SEC),dispatch_get_main_queue(),^{
            if (self->stopping || self->recoveryEpoch!=epoch || !self->recovering || hostIdentity(next)!=ident) return;
            NSLog(@"BarFold: replacement ready, one login retry");
            self->attempts=3;
            [self refresh:manualDelay];
        });
    });
}
- (void)verifyResponse:(NSUInteger)epoch {
    pid_t pid=loginOwner;
    uint64_t identity=watchedInstance;
    if (dryRun || testMode || stopping || !identity || epoch!=recoveryEpoch) return;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,4*NSEC_PER_SEC),dispatch_get_global_queue(QOS_CLASS_UTILITY,0),^{
        Response result=responseFor(pid,identity);
        dispatch_async(dispatch_get_main_queue(),^{
            if (epoch!=self->recoveryEpoch || self->stopping || self->locked ||
                self->watchedInstance!=identity || hostIdentity(pid)!=identity) return;
            if (result!=Missed || self->recovering || dryRun || testMode) {
                NSLog(@"BarFold: login response %@, no restart",result==Responded?@"confirmed":@"unconfirmed");
                [self cancelRecovery]; return;
            }
            NSArray *list=readList();
            NSDictionary *session=CFBridgingRelease(CGSessionCopyCurrentDictionary());
            if (!list || ![entry(list).lastObject[@"isAllowed"] isEqual:@NO] ||
                ![session[(__bridge NSString *)kCGSessionOnConsoleKey] boolValue] ||
                [session[@"CGSSessionScreenIsLocked"] boolValue] || !self->stream.running ||
                !reserveOnce(sessionToken()) || hostIdentity(pid)!=identity) return;
            self->recovering=YES;
            NSLog(@"BarFold: login preference updates unacknowledged, requesting one restart");
            if (kill(pid,SIGTERM)==0) [self awaitReplacement:pid epoch:epoch remaining:15];
            else NSLog(@"BarFold: restart request failed, no further attempts");
        });
    });
}
// Wake verification is independent of login recovery. It cannot restart the agent.
- (void)finishWakeCheck:(Response)result token:(NSUInteger)token {
    if (!wakePass || token!=verificationID || stopping || locked) return;
    if (!testMode && (!wakeIdentity || hostIdentity(wakePID)!=wakeIdentity)) result=Unknown;
    if (result==Missed && wakePass==1) {
        NSArray *list=readList();
        if (list && [entry(list).lastObject[@"isAllowed"] isEqual:@NO]) {
            NSLog(@"BarFold: wake change unacknowledged, retrying once with 1.5 seconds");
            wakePass=2; ++verificationID;
            attempts=3;
            [self refresh:manualDelay];
            return;
        }
        result=Unknown;
    }
    NSLog(@"BarFold: wake attempt %lu response %@",(unsigned long)wakePass,
          result==Responded ? @"confirmed" : result==Missed ? @"missing after retry" : @"unknown");
    wakePass=0; ++verificationID;
}
- (void)verifyWakeFrom:(NSDate *)start token:(NSUInteger)token {
    if (testMode || dryRun || !wakePass || token!=verificationID) return;
    pid_t pid=wakePID;
    uint64_t identity=wakeIdentity;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,2*NSEC_PER_SEC),dispatch_get_global_queue(QOS_CLASS_UTILITY,0),^{
        Response result=identity && hostIdentity(pid)==identity ? recordedSince(pid,identity,start) : Unknown;
        dispatch_async(dispatch_get_main_queue(),^{ [self finishWakeCheck:result token:token]; });
    });
}
- (void)startWakeRefresh {
    [self cancelRecovery];
    wakePass=1;
    wakePID=testMode ? simulatedOwner : currentPID(hostID);
    wakeIdentity=testMode ? 1 : hostIdentity(wakePID);
    [self refresh:wakeDelay];
}
- (void)retry {
    [self cancelRecovery];
    [self report:problem ?: @"Update failed"];
    if (++attempts<3) [self schedule:3 action:^{ [self refresh:wakeDelay]; }];
}
- (void)refresh:(NSTimeInterval)delay {
    if (stopping || dryRun) return;
    [pending invalidate]; pending=nil;
    NSArray *list=readList();
    if (!list) { [self retry]; return; }
    // Never replace the user's pre-session value after a forced exit.
    if (![prefs() objectForKey:backup]) {
        [prefs() setObject:entry(list) forKey:backup];
        if (![prefs() synchronize]) { [self report:@"Cannot save restore point"]; return; }
    }
    if (![prefs() arrayForKey:backup]) { [self report:@"Invalid restore record"]; return; }
    if (!writeList(list,edited(list,@YES,nil))) { [self retry]; return; }
    NSUInteger token=verificationID;
    [self schedule:delay action:^{
        NSArray *fresh=readList();
        NSDate *writeStart=NSDate.date;
        if (!fresh || !writeList(fresh,edited(fresh,@NO,nil))) { [self retry]; return; }
        self->completions++;
        if (!testMode && !dryRun) dispatch_after(dispatch_time(DISPATCH_TIME_NOW,NSEC_PER_SEC),dispatch_get_main_queue(),^{
            if (!self->locked && !self->stopping && token==self->verificationID) logPointer(@"after refresh");
        });
        [self verifyWakeFrom:writeStart token:token];
        if (self->watchedInstance) {
            if (self->recovering) [self cancelRecovery];
            else [self verifyResponse:self->recoveryEpoch];
        }
        if (!testMode) NSLog(@"BarFold: menu preference saved");
    }];
}
// Process launch does not establish that MenuBarAgent has created the item.
// Arm before subscribing. There is deliberately no startup timer.
- (void)beginStartup {
    loginPending=YES;
    waiting=YES;
    [self listen];
    if (!testMode) NSLog(@"BarFold: waiting for login registration");
}
// The process keeps running. Use the absence of new menu item registrations
// from the same live process as a best-effort startup readiness check.
- (BOOL)ownerAlive:(pid_t)pid {
    if (testMode) return pid==simulatedOwner;
    NSRunningApplication *owner=[NSRunningApplication runningApplicationWithProcessIdentifier:pid];
    return owner && !owner.terminated && [owner.bundleIdentifier isEqual:@"com.apple.MenuBarAgent"];
}
- (void)loginActivity:(pid_t)pid targetScene:(NSString *)scene {
    if (!loginPending || !waiting || stopping || pid<=0) return;
    if (loginOwner && loginOwner!=pid) {
        [pending invalidate]; pending=nil; loginOwner=0;
    }
    if (scene.length) loginOwner=pid;
    if (!loginOwner) return;
    [self schedule:loginQuiet action:^{
        if (!self->loginPending || !self->waiting || self->stopping) return;
        if (![self ownerAlive:pid] || (!testMode && !self->stream.running)) {
            self->loginOwner=0;
            return;
        }
        self->loginPending=NO; self->waiting=NO; self->wakeHandled=YES;
        if (!testMode) {
            NSLog(@"BarFold: login registration quiet for five seconds");
            if (self->loginCheck) {
                puts("PASS: current login registration recovered and five quiet seconds observed. No preferences written.");
                fflush(stdout); [NSApp terminate:nil]; return;
            }
            [self closeStream]; [self listen];
            [self cancelRecovery];
            self->watchedInstance=hostIdentity(pid);
        }
        [self refresh:1.5];
    }];
}
- (void)registration:(NSString *)scene {
    if (!scene.length || [lastScene isEqual:scene]) return;
    lastScene=scene;
    if (!waiting || stopping) return;
    if (loginPending) return;
    waiting=NO;
    wakeHandled=YES;
    if (probe) {
        puts("PASS: live test registration");
        fflush(stdout);
        [NSApp terminate:nil];
        return;
    }
    if (!testMode) NSLog(@"BarFold: registration received during wake");
    [self startWakeRefresh];
}
- (void)consume:(NSData *)data {
    if (!partial) partial=[NSMutableData data];
    [partial appendData:data];
    NSUInteger start=0;
    const unsigned char *bytes=partial.bytes;
    for (NSUInteger i=0;i<partial.length;i++) {
        if (bytes[i]!='\n') continue;
        NSData *line=[partial subdataWithRange:NSMakeRange(start,i-start)];
        start=i+1;
        id record=[NSJSONSerialization JSONObjectWithData:line options:0 error:nil];
        if (![record isKindOfClass:NSDictionary.class]) continue;
        NSString *message=record[@"eventMessage"];
        if (![message isKindOfClass:NSString.class] || ![message hasPrefix:@"hosting client "]) continue;
        NSString *owner=probe?[NSString stringWithFormat:@"[%d-",NSProcessInfo.processInfo.processIdentifier]:
            [NSString stringWithFormat:@"-%@]",agent];
        NSArray *parts=[message componentsSeparatedByString:@" for scene "];
        NSString *scene=([message containsString:owner] && parts.count==2)?parts.lastObject:nil;
        if (loginPending) [self loginActivity:[record[@"processID"] intValue] targetScene:scene];
        else if (scene) [self registration:scene];
    }
    if (start) [partial replaceBytesInRange:NSMakeRange(0,start) withBytes:NULL length:0];
    if (partial.length>65536) [partial setLength:0];
}
- (void)closeStream {
    if (loginPending && loginOwner) {
        [pending invalidate]; pending=nil; loginOwner=0;
    }
    pipeReader.readabilityHandler=nil;
    pipeReader=nil;
    if (stream.running) [stream terminate];
    stream=nil; partial=nil;
}
// Recover a broken subscription without triggering preference changes.
- (void)reconnect {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,5*NSEC_PER_SEC),dispatch_get_main_queue(),^{
        if (!self->stopping && !self->stream) [self listen];
    });
}
- (void)checkHistoryForStream:(NSTask *)source {
    if (!loginPending || stopping || source!=stream || loginOwner) return;
    pid_t owner=currentPID(@"com.apple.MenuBarAgent"), client=currentPID(agent);
    if (!owner || !client) return;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY,0), ^{
        if (!registeredEarlier(owner,client)) return;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (self->stream!=source || self->stopping || !self->loginPending || self->loginOwner ||
                ![self ownerAlive:owner] || currentPID(agent)!=client) return;
            NSLog(@"BarFold: recovered earlier registration for this login");
            [self loginActivity:owner targetScene:@"history"];
        });
    });
}
- (void)listen {
    if (testMode || stopping || stream.running) return;
    [self closeStream];
    NSString *client=probe?[NSString stringWithFormat:@"[%d-",NSProcessInfo.processInfo.processIdentifier]:
        [NSString stringWithFormat:@"-%@]",agent];
    NSString *predicate=[NSString stringWithFormat:@"process == 'MenuBarAgent' AND category == 'StatusBar' AND eventMessage BEGINSWITH 'hosting client' AND eventMessage CONTAINS '%@'",client];
    if (loginPending) predicate=@"process == 'MenuBarAgent' AND category == 'StatusBar' AND eventMessage BEGINSWITH 'hosting client'";
    stream=[NSTask new];
    stream.executableURL=[NSURL fileURLWithPath:@"/usr/bin/log"];
    stream.arguments=@[@"stream",@"--style",@"ndjson",@"--level",@"info",@"--predicate",predicate];
    NSPipe *pipe=[NSPipe pipe]; stream.standardOutput=pipe;
    pipeReader=pipe.fileHandleForReading;
    __weak BarFold *weakSelf=self;
    pipeReader.readabilityHandler=^(NSFileHandle *reader) {
        NSData *chunk=reader.availableData;
        if (!chunk.length) reader.readabilityHandler=nil;
        dispatch_async(dispatch_get_main_queue(), ^{
            BarFold *app=weakSelf;
            if (!app || app->stopping || reader!=app->pipeReader) return;
            if (chunk.length) [app consume:chunk];
            else { [app closeStream]; NSLog(@"BarFold: stream ended, reconnecting"); [app reconnect]; }
        });
    };
    NSError *error=nil;
    if (![stream launchAndReturnError:&error]) {
        [self closeStream]; NSLog(@"BarFold: listener unavailable, reconnecting"); [self reconnect];
    } else if (loginPending) {
        NSTask *source=stream;
        // Allow log stream to subscribe before taking a historical snapshot.
        for (NSNumber *delay in @[@0.4,@4.0])
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW,delay.doubleValue*NSEC_PER_SEC),dispatch_get_main_queue(),^{
                [self checkHistoryForStream:source];
            });
    }
}
// A single return can generate multiple workspace and distributed notices.
// Only a new sleep, lock or session departure opens another cycle.
- (void)depart:(NSNotification *)notification {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self depart:notification]; });
        return;
    }
    [self cancelRecovery];
    if ([notification.name isEqual:@"com.apple.screenIsLocked"]) locked=YES;
    wakeHandled=NO;
    // Cancel a queued fallback only. Never interrupt the closing write.
    if (waiting) {
        if (loginPending) [self closeStream];
        loginPending=NO; waiting=NO;
        [pending invalidate]; pending=nil;
    }
}
- (void)wake:(NSNotification *)notification {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self wake:notification]; });
        return;
    }
    if ([notification.name isEqual:@"com.apple.screenIsUnlocked"]) locked=NO;
    if (selecting || locked || wakeHandled || waiting || stopping) return;
    logPointer(@"wake");
    attempts=0;
    [self listen];
    waiting=YES;
    [self schedule:settleDelay action:^{
        if (!self->waiting) return;
        self->waiting=NO;
        self->wakeHandled=YES;
        if (!testMode) NSLog(@"BarFold: timer fallback during wake");
        [self startWakeRefresh];
    }];
}
- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication *)sender { return NO; }
- (void)manualOpen {
    if (dryRun || stopping) return;
    [self cancelRecovery];
    if (!testMode && !ready) return;
    logPointer(@"open");
    BOOL wasWaitingForLogin=loginPending;
    loginPending=NO;
    if (wasWaitingForLogin) { [self closeStream]; [self listen]; }
    waiting=NO;
    attempts=0;
    if (!testMode) NSLog(@"BarFold: manual refresh started");
    [self refresh:manualDelay];
}
- (void)startForLogin:(BOOL)login {
    if (!testMode && !ready) return;
    if (login) { logPointer(@"login"); [self beginStartup]; }
    else { [self listen]; [self manualOpen]; }
}
- (void)handleControl:(NSModalResponse)choice {
    if (stopping || selecting || dryRun) return;
    if (choice==NSAlertSecondButtonReturn) {
        if (testMode && [self applicationShouldTerminate:NSApp]==NSTerminateNow) [self applicationWillTerminate:[NSNotification notificationWithName:NSApplicationWillTerminateNotification object:nil]];
        else if (!testMode) [NSApp terminate:nil];
        return;
    }
    if (choice!=NSAlertFirstButtonReturn) return;
    if (!testMode && !restoreFolder()) {
        selecting=YES;
        [self cancelRecovery];
        [pending invalidate]; pending=nil;
        waiting=NO;
        BOOL granted=chooseFolder();
        selecting=NO;
        if (!granted) { [NSApp terminate:nil]; return; }
    }
    [self manualOpen];
}
- (BOOL)applicationShouldHandleReopen:(NSApplication *)sender hasVisibleWindows:(BOOL)visible {
    if (selecting || dryRun || stopping || testMode) return NO;
    [sender activateIgnoringOtherApps:YES];
    if (controls) {
        [controls.window makeKeyAndOrderFront:nil];
        return NO;
    }
    controls=[NSAlert new];
    controls.alertStyle=NSAlertStyleInformational;
    controls.messageText=@"BarFold is running";
    controls.informativeText=@"";
    [controls addButtonWithTitle:@"Refresh BarFold"];
    [controls addButtonWithTitle:@"Quit BarFold"];
    NSButton *cancel=[controls addButtonWithTitle:@"Cancel"];
    cancel.keyEquivalent=@"\033";
    NSModalResponse choice=[controls runModal];
    controls=nil;
    [self handleControl:choice];
    return NO;
}
- (void)applicationWillFinishLaunching:(NSNotification *)note {
    loginAtWillFinish=loginLaunch(NSAppleEventManager.sharedAppleEventManager.currentAppleEvent);
}
- (void)applicationDidFinishLaunching:(NSNotification *)note {
    loginCheck=[NSProcessInfo.processInfo.arguments containsObject:@"--login-check"];
    if (loginCheck) {
        dryRun=YES; [self beginStartup];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,20*NSEC_PER_SEC),dispatch_get_main_queue(),^{
            fprintf(stderr,"No settled registration in 20 seconds\n"); [self closeStream]; exit(2);
        });
        return;
    }
    probe=[NSProcessInfo.processInfo.arguments containsObject:@"--event-check"];
    if (probe) {
        dryRun=YES; waiting=YES;
        [self listen];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,NSEC_PER_SEC),dispatch_get_main_queue(),^{
            NSStatusItem *item=[NSStatusBar.systemStatusBar statusItemWithLength:NSVariableStatusItemLength];
            item.button.title=@"BF Test";
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW,5*NSEC_PER_SEC),dispatch_get_main_queue(),^{
                [NSStatusBar.systemStatusBar removeStatusItem:item];
                puts("No live registration observed"); [NSApp terminate:nil];
            });
        });
        return;
    }
    if (dryRun) {
        printf("Accessory app: %d, windows: %lu\n",NSApp.activationPolicy==NSApplicationActivationPolicyAccessory,(unsigned long)NSApp.windows.count);
        fflush(stdout);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,45*NSEC_PER_SEC),dispatch_get_main_queue(),^{ [NSApp terminate:nil]; });
        return;
    }
    BOOL login=loginAtWillFinish || loginLaunch(NSAppleEventManager.sharedAppleEventManager.currentAppleEvent) ||
        loginLaunch(note.userInfo[@"NSAppleEvent"]);
    selecting=YES;
    BOOL granted=restoreFolder() || (!login && chooseFolder());
    selecting=NO;
    if (!granted) {
        if (login) NSLog(@"BarFold: open manually to set up folder access.");
        [NSApp terminate:nil];
        return;
    }
    activeSession=YES;
    [self startForLogin:login];
    NSNotificationCenter *events=NSWorkspace.sharedWorkspace.notificationCenter;
    for (NSString *name in @[NSWorkspaceWillSleepNotification,NSWorkspaceScreensDidSleepNotification,NSWorkspaceSessionDidResignActiveNotification])
        [events addObserver:self selector:@selector(depart:) name:name object:nil];
    [NSDistributedNotificationCenter.defaultCenter addObserver:self selector:@selector(depart:) name:@"com.apple.screenIsLocked" object:nil suspensionBehavior:NSNotificationSuspensionBehaviorDeliverImmediately];
    for (NSString *name in @[NSWorkspaceDidWakeNotification,NSWorkspaceScreensDidWakeNotification,NSWorkspaceSessionDidBecomeActiveNotification])
        [events addObserver:self selector:@selector(wake:) name:name object:nil];
    [NSDistributedNotificationCenter.defaultCenter addObserver:self selector:@selector(wake:) name:@"com.apple.screenIsUnlocked" object:nil suspensionBehavior:NSNotificationSuspensionBehaviorDeliverImmediately];
}
- (NSApplicationTerminateReply)applicationShouldTerminate:(NSApplication *)sender {
    if (dryRun || !activeSession || quitChecked) return NSTerminateNow;
    if (enableIndicator()) {
        quitChecked=YES;
        return NSTerminateNow;
    }
    NSLog(@"BarFold: indicator update failed: %@",problem);
    if (testMode) return NSTerminateCancel;
    NSAlert *warning=[NSAlert new];
    warning.messageText=@"Couldn’t confirm the indicator is enabled";
    warning.informativeText=[NSString stringWithFormat:@"%@\n\nThe stacked-pointer indicator may stay hidden. Choose Keep Running to check folder access, then try quitting again.",problem ?: @"Control Center did not confirm the update."];
    [warning addButtonWithTitle:@"Keep Running"];
    [warning addButtonWithTitle:@"Quit Anyway"];
    if ([warning runModal]!=NSAlertSecondButtonReturn) return NSTerminateCancel;
    quitChecked=YES;
    return NSTerminateNow;
}
- (void)applicationWillTerminate:(NSNotification *)note {
    [self cancelRecovery];
    stopping=YES; loginPending=NO; waiting=NO; [self closeStream];
    [pending invalidate]; pending=nil;
    if (!dryRun && activeSession && !quitChecked && !enableIndicator())
        NSLog(@"BarFold: indicator update failed: %@",problem);
    releaseFolder();
}
- (BOOL)check {
    if (evidence(NO,NO,NO)!=Unknown || evidence(YES,NO,YES)!=Unknown ||
        evidence(YES,YES,NO)!=Responded || evidence(YES,NO,NO)!=Missed ||
        !reserveOnce(@"test-session") || reserveOnce(@"test-session") || reserveOnce(nil)) return NO;
    puts("PASS: response classification, incomplete evidence, one reservation per session");
    NSString *fixture=domain;
    if (fileReady()) return NO;
    NSString *target=[fixture stringByAppendingPathExtension:@"plist"];
    if ([NSFileManager.defaultManager fileExistsAtPath:target]) return NO;
    NSArray *other=@[@{@"bundle":@{@"_0":@"com.pavostudio.lwtray"}},@{@"isAllowed":@YES}];
    if (![@{key:encode(other)} writeToFile:[domain stringByAppendingString:@".plist"] atomically:YES]) return NO;
    if (!fileReady()) return NO;
    domain=[fixture stringByAppendingString:@"-alias"];
    NSString *alias=[domain stringByAppendingPathExtension:@"plist"];
    if (symlink(target.fileSystemRepresentation,alias.fileSystemRepresentation)!=0 || readList()) return NO;
    domain=fixture;
    if (chmod(target.fileSystemRepresentation,0400)!=0 || (geteuid()!=0 && fileReady())) return NO;
    if (chmod(target.fileSystemRepresentation,0600)!=0 || !fileReady()) return NO;
    puts("PASS: missing file, symlink, restricted file and writable fixture");
    if (keepFolder(nil,YES) || keepFolder(expectedFolder().URLByDeletingLastPathComponent,YES)
        || [prefs() objectForKey:folderKey] || restoreFolder()) return NO;
    if (!keepFolder(expectedFolder(),YES)) return NO;
    releaseFolder();
    if (!restoreFolder()) return NO;
    releaseFolder();
    [prefs() removeObjectForKey:folderKey];
    puts("PASS: empty and wrong selections rejected, temporary bookmark saved and reopened");
    NSAppleEventDescriptor *launch=[NSAppleEventDescriptor appleEventWithEventClass:kCoreEventClass eventID:kAEOpenApplication targetDescriptor:nil returnID:kAutoGenerateReturnID transactionID:kAnyTransactionID];
    if (loginLaunch(launch) || loginLaunch(nil)) return NO;
    [launch setParamDescriptor:[NSAppleEventDescriptor descriptorWithEnumCode:keyAELaunchedAsLogInItem] forKeyword:keyAEPropData];
    if (!loginLaunch(launch)) return NO;
    [self startForLogin:loginLaunch(launch)];
    if (!waiting || !loginPending || pending || [prefs() objectForKey:backup]) return NO;
    simulatedOwner=12;
    [self loginActivity:12 targetScene:@"login"];
    if (!pending || [prefs() objectForKey:backup]) return NO;
    [pending fire];
    [self depart:[NSNotification notificationWithName:NSWorkspaceScreensDidSleepNotification object:nil]];
    [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:1.9]];
    if (completions!=1 || ![readList() isEqual:edited(other,@NO,nil)]) return NO;
    [self wake:nil];
    NSTimer *first=pending;
    [self wake:nil];
    if (!first.valid || pending!=first || fabs(pending.fireDate.timeIntervalSinceNow-settleDelay)>0.02) return NO;
    // Simulate a late re-registration 292 ms after unlock, as observed on this Mac.
    [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.292]];
    NSArray *off=edited(other,@NO,nil);
    if (![readList() isEqual:off] || !writeList(off,edited(other,@YES,nil))) return NO;
    [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.75]];
    if (completions!=2 || ![readList() isEqual:off] || wakePass!=1) return NO;
    [self finishWakeCheck:Responded token:verificationID];
    if (wakePass || pending) return NO;
    [self wake:nil];
    if (waiting || pending) return NO;
    NSNotification *lock=[NSNotification notificationWithName:@"com.apple.screenIsLocked" object:nil];
    NSNotification *unlock=[NSNotification notificationWithName:@"com.apple.screenIsUnlocked" object:nil];
    [self depart:lock];
    [self wake:nil]; // display comes back before unlock
    if (pending || waiting) return NO;
    [self wake:unlock];
    NSTimer *fallback=pending;
    NSString *event=[NSString stringWithFormat:@"{\"eventMessage\":\"hosting client 0[1-%@] for scene test\"}\n", agent];
    [self consume:[@"{\"eventMessage\":\"hosting client 0[2-other] for scene other\"}\n" dataUsingEncoding:NSUTF8StringEncoding]];
    if (!waiting || !fallback.valid) return NO;
    [self consume:[[event substringToIndex:14] dataUsingEncoding:NSUTF8StringEncoding]];
    [self consume:[[event substringFromIndex:14] dataUsingEncoding:NSUTF8StringEncoding]];
    if (fallback.valid || waiting || !pending || fabs(pending.fireDate.timeIntervalSinceNow-wakeDelay)>0.03) return NO;
    NSTimer *finish=pending;
    [self registration:@"test"]; [self registration:@"self-generated"];
    [self wake:nil]; // late notification while the second write is pending
    if (pending!=finish) return NO;
    [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.65]];
    if (completions!=3 || ![readList() isEqual:off]) return NO;
    [self wake:nil];
    [self wake:unlock];
    [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.75]];
    if (waiting || pending || completions!=3 || ![readList() isEqual:off]) return NO;
    if (wakePass!=1) return NO;
    NSUInteger firstToken=verificationID;
    [self finishWakeCheck:Missed token:firstToken];
    if (wakePass!=2 || !pending || fabs(pending.fireDate.timeIntervalSinceNow-1.5)>0.05) return NO;
    [self finishWakeCheck:Missed token:firstToken];
    if (wakePass!=2) return NO;
    [pending fire];
    [self finishWakeCheck:Missed token:verificationID];
    if (wakePass || completions!=4 || pending || ![readList() isEqual:off]) return NO;
    [self startWakeRefresh]; [pending fire];
    [self finishWakeCheck:Unknown token:verificationID];
    if (wakePass || pending) return NO;
    NSUInteger stale=verificationID;
    [self cancelRecovery];
    [self finishWakeCheck:Missed token:stale];
    if (pending || wakePass) return NO;
    puts("PASS: wake acknowledgement, one slower retry, duplicate and stale callbacks, unavailable logs");
    BarFold *cold=[BarFold new];
    [cold startForLogin:YES];
    [cold consume:[@"{\"eventMessage\":\"hosting client 0[2-other] for scene unrelated\"}\n" dataUsingEncoding:NSUTF8StringEncoding]];
    [cold wake:unlock];
    [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:7.05]];
    if (cold->pending || !cold->waiting || cold->completions || ![readList() isEqual:off]) return NO;
    cold->simulatedOwner=44;
    [cold loginActivity:43 targetScene:@"stale"];
    [cold->pending fire];
    if (!cold->waiting || cold->pending || cold->completions) return NO;
    [cold loginActivity:43 targetScene:@"stale-again"];
    [cold loginActivity:44 targetScene:nil];
    if (cold->pending || cold->loginOwner) return NO;
    NSString *loginEvent=[event stringByReplacingOccurrencesOfString:@"{" withString:@"{\"processID\":44,"];
    [cold consume:[loginEvent dataUsingEncoding:NSUTF8StringEncoding]];
    NSTimer *loginWrite=cold->pending;
    if (!cold->loginPending || !loginWrite.valid) return NO;
    [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:1]];
    [cold consume:[@"{\"processID\":44,\"eventMessage\":\"hosting client 0[2-other] for scene busy\"}\n" dataUsingEncoding:NSUTF8StringEncoding]];
    if (loginWrite.valid || !cold->pending) return NO;
    [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:4.5]];
    if (!cold->loginPending || cold->completions || ![readList() isEqual:off]) return NO;
    [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:2.5]];
    if (cold->loginPending || cold->completions!=1 || ![readList() isEqual:off]) return NO;
    puts("PASS: agent exit, replacement, registration burst and five quiet seconds");
    BarFold *missing=[BarFold new];
    [missing beginStartup];
    [missing wake:unlock];
    if (!missing->waiting || !missing->loginPending || missing->pending || missing->completions) return NO;
    [missing handleControl:NSAlertThirdButtonReturn];
    if (!missing->loginPending || !missing->waiting || missing->pending || missing->stopping || ![readList() isEqual:off]) return NO;
    [missing handleControl:NSAlertFirstButtonReturn];
    if (missing->loginPending || missing->waiting || !missing->pending || fabs(missing->pending.fireDate.timeIntervalSinceNow-1.5)>0.05) return NO;
    [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:1.9]];
    if (missing->completions!=1 || ![readList() isEqual:off]) return NO;
    BarFold *manual=[BarFold new];
    [manual startForLogin:NO];
    if (!manual->pending || manual->loginPending || manual->waiting || ![readList() isEqual:edited(other,@YES,nil)]) return NO;
    [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:1.9]];
    if (manual->completions!=1 || ![readList() isEqual:off]) return NO;
    puts("PASS: launch event classification, manual startup and reopen during login wait");
    puts("PASS: no startup timer, unrelated signal ignored, seven-second login delay, duplicate suppression");
    [self depart:[NSNotification notificationWithName:NSWorkspaceScreensDidSleepNotification object:nil]];
    [self wake:nil];
    if (!waiting || !pending) return NO;
    activeSession=YES;
    NSArray *enabled=edited(other,@YES,nil);
    [prefs() setObject:entry(off) forKey:backup];
    NSString *savedDomain=domain;
    domain=[domain stringByAppendingString:@"-missing"];
    if ([self applicationShouldTerminate:NSApp]!=NSTerminateCancel || quitChecked || ![prefs() objectForKey:backup]) return NO;
    domain=savedDomain;
    [self handleControl:NSAlertSecondButtonReturn];
    if (!stopping) return NO;
    puts("PASS: Cancel preserves login wait, Refresh starts manual update, Quit invokes shutdown");
    if (pending || !quitChecked || ![readList() isEqual:enabled] || [prefs() objectForKey:backup]) return NO;
    if (!enableIndicator() || ![readList() isEqual:enabled]) return NO;
    if (!writeList(enabled,other) || !enableIndicator() || ![readList() isEqual:enabled]) return NO;
    puts("PASS: quit enables hidden, already enabled and absent entries, preserves unrelated items and detects failed access");
    return YES;
}
@end
int main(int argc, const char **argv) {
    @autoreleasepool {
        __attribute__((objc_precise_lifetime)) BarFold *app=[BarFold new];
        if (argc==2 && !strcmp(argv[1],"--visibility-check")) { puts(pointerObservation().UTF8String); return 0; }
        if (argc==2 && !strcmp(argv[1],"--response-check")) {
            pid_t pid=currentPID(hostID);
            uint64_t identity=hostIdentity(pid);
            Response r=responseFor(pid,identity);
            printf("Read only: identity=%d session=%d response=%ld (0 unknown, 1 confirmed, 2 missed)\n",!!identity,!!sessionToken(),(long)r);
            return r==Unknown ? 1 : 0;
        }
        testMode=argc==2 && !strcmp(argv[1],"--check");
        dryRun=argc==2 && !strcmp(argv[1],"--window-check");
        if (testMode) {
            NSString *unique=NSUUID.UUID.UUIDString;
            isolated=[[NSUserDefaults alloc] initWithSuiteName:unique];
            NSString *dir=[NSTemporaryDirectory() stringByAppendingPathComponent:unique];
            if (![NSFileManager.defaultManager createDirectoryAtPath:dir withIntermediateDirectories:NO attributes:nil error:nil]) return 2;
            domain=[dir stringByAppendingPathComponent:@"fixture"];
            BOOL success=[app check];
            [isolated removePersistentDomainForName:unique];
            [NSFileManager.defaultManager removeItemAtPath:dir error:nil];
            if (success) puts("PASS: one automatic refresh per cycle, lock gating, next sleep, registration, split events, duplicates, startup, 500 ms fallback, 100 ms wake, late registration, repeat unlock, unrelated entries, quit and enable");
            return success?0:1;
        }
        domain=[NSHomeDirectory() stringByAppendingPathComponent:@"Library/Group Containers/group.com.apple.controlcenter/Library/Preferences/group.com.apple.controlcenter"];
        if (argc==2 && !strcmp(argv[1],"--access-check")) {
            if (!restoreFolder() && !readList()) { fprintf(stderr,"%s\n",problem.UTF8String); return 1; }
            puts("File opened read/write and settings parsed. No writes attempted. Grant scope and persistence unknown.");
            return 0;
        }
        [NSApplication sharedApplication];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
        NSApp.delegate=app;
        [NSApp run];
    }
    return 0;
}
