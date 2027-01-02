#import <AppKit/AppKit.h>
@interface CGVirtualDisplayMode : NSObject
- (instancetype)initWithWidth:(unsigned)w height:(unsigned)h refreshRate:(double)r;
@end
@interface CGVirtualDisplaySettings : NSObject
@property(retain) NSArray *modes; @property unsigned hiDPI;
@end
@interface CGVirtualDisplayDescriptor : NSObject
@property(retain) dispatch_queue_t queue; @property(retain) NSString *name; @property unsigned maxPixelsWide, maxPixelsHigh, productID, vendorID, serialNum; @property CGSize sizeInMillimeters; @property CGPoint redPrimary, greenPrimary, bluePrimary, whitePoint; @property(copy) void (^terminationHandler)(id,id);
@end
@interface CGVirtualDisplay : NSObject
- (instancetype)initWithDescriptor:(CGVirtualDisplayDescriptor*)d; - (BOOL)applySettings:(CGVirtualDisplaySettings*)s; @property(readonly) unsigned displayID;
@end
int main(int n,char**a){ @autoreleasepool{
CGVirtualDisplayDescriptor*d=[NSClassFromString(@"CGVirtualDisplayDescriptor") new]; d.queue=dispatch_get_main_queue(); d.name=@"Film"; d.maxPixelsWide=3840; d.maxPixelsHigh=2400; d.sizeInMillimeters=CGSizeMake(345,215); d.productID=0x1234; d.vendorID=0x3456; d.serialNum=1; d.redPrimary=CGPointMake(.64,.33); d.greenPrimary=CGPointMake(.30,.60); d.bluePrimary=CGPointMake(.15,.06); d.whitePoint=CGPointMake(.3127,.3290);
CGVirtualDisplay*v=[[NSClassFromString(@"CGVirtualDisplay") alloc] initWithDescriptor:d];
CGVirtualDisplaySettings*s=[NSClassFromString(@"CGVirtualDisplaySettings") new]; s.hiDPI=1; s.modes=@[[[NSClassFromString(@"CGVirtualDisplayMode") alloc] initWithWidth:atoi(a[1]) height:atoi(a[2]) refreshRate:60]];
BOOL ok=[v applySettings:s]; printf("%d %u\n",ok,v.displayID); fflush(stdout);
CGDisplayConfigRef c; CGBeginDisplayConfiguration(&c); CGConfigureDisplayOrigin(c,v.displayID,0,0); CGConfigureDisplayOrigin(c,CGMainDisplayID(),1920,0); CGCompleteDisplayConfiguration(c,kCGConfigureForSession);
dispatch_main(); }}
