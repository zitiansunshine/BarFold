// Only retain a user-selected URL for the one expected directory.
static NSString *const folderKey=@"ControlCenterFolderBookmark";
static NSURL *heldFolder;
static BOOL scoped, selecting, ready;
static NSURL *expectedFolder(void) {
    return [NSURL fileURLWithPath:domain.stringByDeletingLastPathComponent isDirectory:YES];
}
static BOOL correctFolder(NSURL *url) {
    if (!url.isFileURL || ![url.path.stringByStandardizingPath isEqual:expectedFolder().path.stringByStandardizingPath]) return NO;
    return YES;
}
static void releaseFolder(void) {
    if (scoped) [heldFolder stopAccessingSecurityScopedResource];
    heldFolder=nil; scoped=NO; ready=NO;
}
static BOOL keepFolder(NSURL *url, BOOL renew) {
    if (!correctFolder(url)) return NO;
    releaseFolder();
    heldFolder=url;
    scoped=[url startAccessingSecurityScopedResource];
    struct stat st;
    if (lstat(url.path.fileSystemRepresentation,&st)!=0 || !S_ISDIR(st.st_mode)) {
        problem=@"The selected folder is unavailable or is a symbolic link.";
        releaseFolder();
        return NO;
    }
    if (!readList()) { releaseFolder(); return NO; }
    ready=YES;
    if (renew) {
        NSData *data=[url bookmarkDataWithOptions:NSURLBookmarkCreationWithSecurityScope
                    includingResourceValuesForKeys:nil relativeToURL:nil error:nil];
        if (data) [prefs() setObject:data forKey:folderKey];
        else NSLog(@"BarFold: could not save folder permission. Setup may repeat.");
    }
    return YES;
}
static BOOL restoreFolder(void) {
    if (ready && readList()) return YES;
    releaseFolder();
    NSData *data=[prefs() dataForKey:folderKey];
    if (!data.length) return NO;
    BOOL stale=NO;
    NSURL *url=[NSURL URLByResolvingBookmarkData:data
        options:NSURLBookmarkResolutionWithSecurityScope|NSURLBookmarkResolutionWithoutUI|NSURLBookmarkResolutionWithoutMounting
        relativeToURL:nil bookmarkDataIsStale:&stale error:nil];
    return keepFolder(url,stale);
}
static BOOL chooseFolder(void) {
    [NSApp activateIgnoringOtherApps:YES];
    NSAlert *intro=[NSAlert new];
    intro.messageText=@"Allow BarFold to update Control Center preferences?";
    intro.informativeText=@"BarFold hides the menu bar warning that apps can control your Mac. Those apps keep their permissions. Select only the Preferences folder shown next. BarFold will try to remember this folder.";
    [intro addButtonWithTitle:@"Choose Folder…"];
    [intro addButtonWithTitle:@"Cancel"];
    if ([intro runModal]!=NSAlertFirstButtonReturn) return NO;
    NSOpenPanel *panel=[NSOpenPanel openPanel];
    panel.canChooseFiles=NO; panel.canChooseDirectories=YES;
    panel.allowsMultipleSelection=NO; panel.canCreateDirectories=NO;
    panel.resolvesAliases=NO;
    panel.prompt=@"Allow Access";
    panel.message=@"Select the Control Center Preferences folder shown below.";
    for (;;) {
        panel.directoryURL=expectedFolder();
        if ([panel runModal]!=NSModalResponseOK) return NO;
        BOOL match=correctFolder(panel.URL);
        if (match && keepFolder(panel.URL,YES)) return YES;
        NSAlert *error=[NSAlert new];
        error.messageText=match ? @"BarFold couldn’t verify access" : @"Choose the Control Center Preferences folder";
        error.informativeText=match ? (problem ?: @"Check the folder permission and try again.") : expectedFolder().path;
        [error addButtonWithTitle:@"Try Again"];
        [error addButtonWithTitle:@"Cancel"];
        if ([error runModal]!=NSAlertFirstButtonReturn) return NO;
    }
}
