//
//  UvcControlInterface.h
//  PtpCameraAgent
//
//  IOUSBLib shim for the video control interface of a USB Video Class camera.
//  Kept in Objective-C because the IOUSBLib plug-in macros aren't visible to Swift.
//

#import <Foundation/Foundation.h>
#import <IOKit/IOKitLib.h>

NS_ASSUME_NONNULL_BEGIN

/// Sends class-specific control requests to one UVC video control interface.
///
/// The interface is deliberately never opened. macOS' UVCAssistant holds it
/// exclusively whenever a UVC camera is connected, so USBInterfaceOpen fails
/// with kIOReturnExclusiveAccess, but requests on the default control pipe
/// go through without it.
@interface UvcControlInterface : NSObject

/// `service` is an IOUSBHostInterface of class 14, subclass 1.
/// Returns nil if the interface can't be accessed.
- (nullable instancetype)initWithService:(io_service_t)service;
- (instancetype)init NS_UNAVAILABLE;

/// The class-specific (CS_INTERFACE) descriptors of the interface, in order,
/// each including its length and type bytes.
@property (nonatomic, readonly) NSArray<NSData *> *classDescriptors;

/// Runs a GET_* request. Returns nil if the camera refuses it or the reply is short.
- (nullable NSData *)getRequest:(uint8_t)request
                       selector:(uint8_t)selector
                         entity:(uint8_t)entity
                         length:(uint16_t)length;

/// Runs a SET_CUR request and returns its result.
- (IOReturn)setCurrent:(NSData *)data selector:(uint8_t)selector entity:(uint8_t)entity;

@end

NS_ASSUME_NONNULL_END
