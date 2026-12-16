#import <Security/AuthSession.h>
#import <signal.h>
#import <sys/proc_info.h>
#import <libproc.h>

static NSString *const hostID=@"com.apple.MenuBarAgent";
static NSString *const restartKey=@"BarFoldRecoveryLogin";
static NSString *sessionToken(void) {
    char boot[64]={0}; size_t len=sizeof(boot);
    SecuritySessionId sid=0;
    if (sysctlbyname("kern.bootsessionuuid",boot,&len,NULL,0) ||
        SessionGetInfo(callerSecuritySession,&sid,NULL)!=0 || !sid) return nil;
    return [NSString stringWithFormat:@"%s/%u",boot,(unsigned)sid];
}
static BOOL reserveOnce(NSString *token) {
    if (!token.length || [[prefs() stringForKey:restartKey] isEqual:token]) return NO;
    [prefs() setObject:token forKey:restartKey];
    return [prefs() synchronize] && [[prefs() stringForKey:restartKey] isEqual:token];
}
// Bind the check to a single instance belonging to this user.
static uint64_t hostIdentity(pid_t pid) {
    if (pid<=1 || currentPID(hostID)!=pid) return 0;
    struct proc_bsdinfo info={0};
    char path[PROC_PIDPATHINFO_MAXSIZE]={0};
    if (proc_pidinfo(pid,PROC_PIDTBSDINFO,0,&info,sizeof(info))!=sizeof(info) ||
        info.pbi_uid!=getuid() || proc_pidpath(pid,path,sizeof(path))<=0 ||
        strcmp(path,"/System/Library/CoreServices/MenuBarAgent.app/Contents/MacOS/MenuBarAgent")) return 0;
    return info.pbi_start_tvsec*1000000ULL+info.pbi_start_tvusec;
}
typedef NS_ENUM(NSInteger, Response) { Unknown, Responded, Missed };
static Response evidence(BOOL registered, BOOL changed, BOOL incomplete) {
    if (changed) return Responded;
    return registered && !incomplete ? Missed : Unknown;
}
// Only consider this session's agent. Any recorded change since it started
// shows it can receive updates. Skip recovery when the evidence is ambiguous.
static Response recordedSince(pid_t pid,uint64_t identity, NSDate *writeStart) {
    if (!identity) return Unknown;
    NSDateFormatter *fmt=[NSDateFormatter new];
    fmt.locale=[NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
    fmt.dateFormat=@"yyyy-MM-dd HH:mm:ss";
    NSString *start=[fmt stringFromDate:writeStart ?: [NSDate dateWithTimeIntervalSince1970:identity/1000000ULL]];
    fmt.dateFormat=@"yyyy-MM-dd HH:mm:ss.SSSSSSZ";
    NSString *filter=[NSString stringWithFormat:@"processID == %d AND process == 'MenuBarAgent' AND category == 'SystemItemMenuBarPreferences' AND eventMessage CONTAINS 'trackedApplications'",pid];
    NSTask *query=[NSTask new];
    query.executableURL=[NSURL fileURLWithPath:@"/usr/bin/log"];
    query.arguments=@[@"show",@"--start",start,@"--style",@"ndjson",@"--predicate",filter];
    NSPipe *pipe=[NSPipe pipe]; query.standardOutput=pipe;
    if (![query launchAndReturnError:nil]) return Unknown;
    NSData *data=[pipe.fileHandleForReading readDataToEndOfFile];
    [query waitUntilExit];
    if (query.terminationStatus || !data.length) return Unknown;
    BOOL registered=NO,changed=NO,incomplete=NO,finished=NO;
    NSUInteger rows=0;
    NSString *records=[[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    for (NSString *line in [records componentsSeparatedByString:@"\n"]) {
        if (!line.length) continue;
        id r=[NSJSONSerialization JSONObjectWithData:[line dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil];
        if (![r isKindOfClass:NSDictionary.class]) { incomplete=YES; continue; }
        if (r[@"finished"]) {
            finished=[r[@"finished"] boolValue] && [r[@"count"] unsignedIntegerValue]==rows;
            continue;
        }
        rows++;
        if ([r[@"eventType"] isEqual:@"timesyncEvent"]) continue;
        NSString *msg=r[@"eventMessage"];
        if ([r[@"processID"] intValue]!=pid || ![msg isKindOfClass:NSString.class]) { incomplete=YES; continue; }
        if ([msg containsString:@"Preferences: register"]) registered=YES;
        else if ([msg containsString:@"Preferences: changed"]) {
            if (!writeStart) { changed=YES; continue; }
            NSString *stamp=r[@"timestamp"];
            NSDate *date=[stamp isKindOfClass:NSString.class] ? [fmt dateFromString:stamp] : nil;
            if (!date) incomplete=YES;
            else if ([date compare:writeStart]!=NSOrderedAscending) changed=YES;
        }
        else incomplete=YES;
    }
    if (writeStart && (incomplete || !finished)) return Unknown;
    return evidence(writeStart!=nil || registered,changed,incomplete || !finished);
}
static Response recordedResponse(pid_t pid,uint64_t identity) {
    return recordedSince(pid,identity,nil);
}

static Response responseFor(pid_t pid,uint64_t identity) {
    if (!identity || hostIdentity(pid)!=identity) return Unknown;
    return recordedResponse(pid,identity);
}
