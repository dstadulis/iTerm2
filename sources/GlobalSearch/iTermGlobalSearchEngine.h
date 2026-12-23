//
//  iTermGlobalSearchEngine.h
//  iTerm2SharedARC
//
//  Created by George Nachman on 8/22/20.
//

#import <Cocoa/Cocoa.h>

#import "iTermFindViewController.h"

@class PTYSession;
@protocol iTermGlobalSearchResultProtocol;

NS_ASSUME_NONNULL_BEGIN

extern const NSUInteger iTermGlobalSearchDefaultMaxResultsPerSession;
extern const NSUInteger iTermGlobalSearchDefaultMaxTotalResults;

@interface iTermGlobalSearchEngine: NSObject
@property (nonatomic) iTermFindMode mode;
@property (nonatomic, readonly, copy) NSString *query;
@property (nonatomic, readonly, copy) void (^handler)(PTYSession * _Nullable, NSArray<id<iTermGlobalSearchResultProtocol>> * _Nullable, double);
@property (nonatomic, readonly, copy) NSArray<PTYSession *> *sessions;
@property (nonatomic, readonly) NSUInteger maxResultsPerSession;
@property (nonatomic, readonly) NSUInteger maxTotalResults;
@property (nonatomic, readonly) BOOL didTruncateResults;

- (instancetype)initWithQuery:(NSString *)query
                     sessions:(NSArray<PTYSession *> *)sessions
                         mode:(iTermFindMode)mode
         maxResultsPerSession:(NSUInteger)maxResultsPerSession
              maxTotalResults:(NSUInteger)maxTotalResults
                      handler:(void (^)(PTYSession * _Nullable session,
                                        NSArray<id<iTermGlobalSearchResultProtocol>> * _Nullable results,
                                        double))handler NS_DESIGNATED_INITIALIZER;

- (instancetype)initWithQuery:(NSString *)query
                     sessions:(NSArray<PTYSession *> *)sessions
                         mode:(iTermFindMode)mode
                      handler:(void (^)(PTYSession * _Nullable session,
                                        NSArray<id<iTermGlobalSearchResultProtocol>> * _Nullable results,
                                        double))handler;
- (instancetype)init NS_UNAVAILABLE;

- (BOOL)didTruncateResultsForSessionGUID:(NSString *)guid;
- (void)stop;

@end

NS_ASSUME_NONNULL_END
