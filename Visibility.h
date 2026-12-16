// Read-only diagnostic. Do not use this result to drive preference updates.
static id visibilityAttribute(AXUIElementRef e, CFStringRef key) {
    CFTypeRef value=NULL;
    if (!e || AXUIElementCopyAttributeValue(e,key,&value)!=kAXErrorSuccess) return nil;
    return CFBridgingRelease(value);
}
static NSString *pointerObservation(void) {
    if (!AXIsProcessTrusted()) return @"unknown (Accessibility access unavailable)";
    pid_t pid=currentPID(agent);
    if (pid<=0) return @"unknown (agent unavailable)";
    id app=CFBridgingRelease(AXUIElementCreateApplication(pid));
    AXUIElementSetMessagingTimeout((__bridge AXUIElementRef)app,0.4);
    id menu=visibilityAttribute((__bridge AXUIElementRef)app,kAXExtrasMenuBarAttribute);
    NSArray *children=visibilityAttribute((__bridge AXUIElementRef)menu,kAXChildrenAttribute);
    if (![children isKindOfClass:NSArray.class]) return @"unknown (menu unavailable)";
    id target=nil;
    for (id child in children) {
        id label=visibilityAttribute((__bridge AXUIElementRef)child,kAXDescriptionAttribute);
        if (![label isEqual:@"System & App Protection Override in use"]) continue;
        if (target) return @"unknown (multiple matches)";
        target=child;
    }
    if (!target) return children.count ? @"unknown (unrecognized label)" : @"absent (empty agent menu)";
    AXUIElementRef item=(__bridge AXUIElementRef)target;
    id pos=visibilityAttribute(item,kAXPositionAttribute), size=visibilityAttribute(item,kAXSizeAttribute);
    CGRect frame=CGRectZero;
    if (!pos || !size || CFGetTypeID((__bridge CFTypeRef)pos)!=AXValueGetTypeID() ||
        CFGetTypeID((__bridge CFTypeRef)size)!=AXValueGetTypeID() ||
        !AXValueGetValue((__bridge AXValueRef)pos,kAXValueCGPointType,&frame.origin) ||
        !AXValueGetValue((__bridge AXValueRef)size,kAXValueCGSizeType,&frame.size) ||
        CGRectIsEmpty(frame)) return @"unknown (invalid frame)";
    CGPoint center=CGPointMake(CGRectGetMidX(frame),CGRectGetMidY(frame));
    uint32_t count=0; CGDirectDisplayID display;
    if (CGGetDisplaysWithPoint(center,1,&display,&count)!=kCGErrorSuccess) return @"unknown (display query failed)";
    if (!count) return @"absent (offscreen)";
    id system=CFBridgingRelease(AXUIElementCreateSystemWide());
    AXUIElementSetMessagingTimeout((__bridge AXUIElementRef)system,0.4);
    AXUIElementRef hit=NULL;
    if (AXUIElementCopyElementAtPosition((__bridge AXUIElementRef)system,center.x,center.y,&hit)!=kAXErrorSuccess || !hit)
        return @"unknown (hit test unavailable)";
    BOOL same=CFEqual(item,hit);
    NSString *role=visibilityAttribute(hit,kAXRoleAttribute);
    CFRelease(hit);
    if (same) return @"present (matching menu item)";
    if ([role isEqual:@"AXMenuBar"]) return @"absent at reported position (menu background)";
    return @"unknown (different element or overlay)";
}
static void logPointer(NSString *event) {
    if (testMode || dryRun) return;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED,0),^{
        @autoreleasepool {
            NSLog(@"BarFold: stacked-pointer [%@] %@",event,pointerObservation());
        }
    });
}
