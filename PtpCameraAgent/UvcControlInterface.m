//
//  UvcControlInterface.m
//  PtpCameraAgent
//

#import "UvcControlInterface.h"

#import <IOKit/IOCFPlugIn.h>
#import <IOKit/usb/IOUSBLib.h>

static const uint8_t kUvcSetCur = 0x01;
static const uint8_t kUvcCsInterface = 0x24;
static const uint32_t kUvcTimeoutMs = 1000;

@implementation UvcControlInterface
{
	IOUSBInterfaceInterface300 **_interface;
	uint8_t _interfaceNumber;
}

- (nullable instancetype)initWithService:(io_service_t)service
{
	if (!(self = [super init]))
		return nil;

	IOCFPlugInInterface **plugin = NULL;
	SInt32 score = 0;
	IOReturn err = IOCreatePlugInInterfaceForService(service, kIOUSBInterfaceUserClientTypeID,
	                                                 kIOCFPlugInInterfaceID, &plugin, &score);
	if (err != kIOReturnSuccess || !plugin)
		return nil;

	(*plugin)->QueryInterface(plugin, CFUUIDGetUUIDBytes(kIOUSBInterfaceInterfaceID300), (LPVOID *)&_interface);
	IODestroyPlugInInterface(plugin);
	if (!_interface)
		return nil;

	if ((*_interface)->GetInterfaceNumber(_interface, &_interfaceNumber) != kIOReturnSuccess)
		return nil;

	NSMutableArray<NSData *> *descriptors = [NSMutableArray array];
	IOUSBDescriptorHeader *descriptor = NULL;
	while ((descriptor = (*_interface)->FindNextAssociatedDescriptor(_interface, descriptor, kUvcCsInterface)))
		[descriptors addObject:[NSData dataWithBytes:descriptor length:descriptor->bLength]];
	_classDescriptors = descriptors;

	return self;
}

- (IOReturn)sendRequest:(uint8_t)request
              direction:(uint8_t)direction
               selector:(uint8_t)selector
                 entity:(uint8_t)entity
                  bytes:(void *)bytes
                 length:(uint16_t)length
                 actual:(nullable uint32_t *)actual
{
	IOUSBDevRequestTO req = {
		.bmRequestType = USBmakebmRequestType(direction, kUSBClass, kUSBInterface),
		.bRequest = request,
		.wValue = (uint16_t)(selector << 8),
		.wIndex = (uint16_t)((entity << 8) | _interfaceNumber),
		.wLength = length,
		.pData = bytes,
		.noDataTimeout = kUvcTimeoutMs,
		.completionTimeout = kUvcTimeoutMs,
	};
	IOReturn err = (*_interface)->ControlRequestTO(_interface, 0, &req);
	if (actual)
		*actual = req.wLenDone;
	return err;
}

- (nullable NSData *)getRequest:(uint8_t)request
                       selector:(uint8_t)selector
                         entity:(uint8_t)entity
                         length:(uint16_t)length
{
	NSMutableData *data = [NSMutableData dataWithLength:length];
	uint32_t actual = 0;
	IOReturn err = [self sendRequest:request direction:kUSBIn selector:selector entity:entity
	                           bytes:data.mutableBytes length:length actual:&actual];
	return (err == kIOReturnSuccess && actual == length) ? data : nil;
}

- (IOReturn)setCurrent:(NSData *)data selector:(uint8_t)selector entity:(uint8_t)entity
{
	NSMutableData *copy = [data mutableCopy];
	return [self sendRequest:kUvcSetCur direction:kUSBOut selector:selector entity:entity
	                   bytes:copy.mutableBytes length:(uint16_t)copy.length actual:NULL];
}

- (void)dealloc
{
	if (_interface)
		(*_interface)->Release(_interface);
}

@end
