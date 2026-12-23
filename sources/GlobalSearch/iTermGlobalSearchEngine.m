//
//  iTermGlobalSearchEngine.m
//  iTerm2SharedARC
//
//  Created by George Nachman on 8/22/20.
//

#import "iTermGlobalSearchEngine.h"

#import "NSArray+iTerm.h"

#import "NSTimer+iTerm.h"
#import "PTYSession.h"
#import "SearchResult.h"
#import "VT100Screen.h"
#import "VT100Screen+Search.h"
#import "iTerm2SharedARC-Swift.h"
#import "iTermGlobalSearchEngineCursor.h"
#import "iTermTextExtractor.h"

@implementation iTermGlobalSearchEngine {
    NSTimer *_timer;
    NSMutableArray<id<iTermGlobalSearchEngineCursorProtocol>> *_cursors;
    NSUInteger _retiredLines;
    NSUInteger _expectedLines;
    BOOL _stopped;
}

- (instancetype)initWithQuery:(NSString *)query
                     sessions:(NSArray<PTYSession *> *)sessions
                         mode:(iTermFindMode)mode
                      handler:(void (^)(PTYSession *,
                                        NSArray<id<iTermGlobalSearchResultProtocol>> *,
                                        double))handler {
    self = [super init];
    if (self) {
        _query = [query copy];
        _handler = [handler copy];
        _mode = mode;
        __weak __typeof(self) weakSelf = self;
        _cursors = [[sessions flatMapWithBlock:^NSArray *(PTYSession *session) {
            NSMutableArray *cursors = [NSMutableArray array];
            if (session.isBrowserSession) {
                iTermGlobalSearchEngineBrowserCursor *cursor = [[iTermGlobalSearchEngineBrowserCursor alloc] initWithQuery:query mode:mode session:session];
                _expectedLines += 1000;
                [cursors addObject:cursor];
            } else {
                iTermGlobalSearchEngineCursor *cursor = [[iTermGlobalSearchEngineCursor alloc] initWithQuery:query mode:mode session:session];
                cursor.willPause = ^(iTermGlobalSearchEngineCursor *cursor) {
                    [weakSelf drain:cursor];
                };
                _expectedLines += cursor.expectedLines;
                [cursors addObject:cursor];

                iTermGlobalSearchEngineFoldCursor *foldCursor = [[iTermGlobalSearchEngineFoldCursor alloc] initWithQuery:query mode:mode session:session];
                _expectedLines += foldCursor.expectedLines;
                [cursors addObject:foldCursor];
            }
            return cursors;
        }] mutableCopy];
        _timer = [NSTimer it_scheduledWeakTimerWithTimeInterval:0
                                                         target:self
                                                       selector:@selector(searchMore:)
                                                       userInfo:nil
                                                        repeats:YES];
    }
    return self;
}

- (void)dealloc {
    [_timer invalidate];
    _timer = nil;
    for (id<iTermGlobalSearchEngineCursorProtocol> cursor in _cursors) {
        [cursor cancel];
    }
    [_cursors removeAllObjects];
}

- (void)drain:(id<iTermGlobalSearchEngineCursorProtocol>)cursor {
    if (_stopped) {
        return;
    }
    [cursor drainFully:^(NSArray<id<iTermGlobalSearchResultProtocol>> *results, NSUInteger retired) {
        if (_stopped) {
            return;
        }
        _retiredLines += retired;
        self.handler(cursor.session, results, [self progressIncludingCursor:cursor]);
    }];
}

- (void)stop {
    if (_stopped) {
        return;
    }
    _stopped = YES;
    [_timer invalidate];
    _timer = nil;
    for (id<iTermGlobalSearchEngineCursorProtocol> cursor in _cursors) {
        [cursor cancel];
    }
    [_cursors removeAllObjects];
    if (self.handler) {
        self.handler(nil, nil, 1);
    }
}

- (void)searchMore:(NSTimer *)timer {
    if (_stopped) {
        return;
    }
    id<iTermGlobalSearchEngineCursorProtocol> cursor = _cursors.firstObject;
    if (!cursor) {
        [self stop];
        return;
    }
    [_cursors removeObjectAtIndex:0];
    const BOOL more = [cursor consumeAvailable:^(NSArray<id<iTermGlobalSearchResultProtocol>> *results, NSUInteger retired) {
        if (_stopped) {
            return;
        }
        _retiredLines += retired;
        self.handler(cursor.session, results, [self progressIncludingCursor:cursor]);
    }];
    if (_stopped) {
        [cursor cancel];
        return;
    }
    if (more) {
        [_cursors addObject:cursor];
        return;
    }
    cursor = [cursor instanceForNextPass];
    if (cursor) {
        [_cursors addObject:cursor];
        return;
    }
    if (_cursors.count == 0) {
        [self stop];
    }
}

- (double)progressIncludingCursor:(id<iTermGlobalSearchEngineCursorProtocol>)additionalCursor {
    if (_expectedLines == 0) {
        return 1.0;
    }
    double done = _retiredLines;

    for (id<iTermGlobalSearchEngineCursorProtocol> cursor in [_cursors arrayByAddingObject:additionalCursor]) {
        done += cursor.approximateLinesSearched;
    }
    return MIN(1, MAX(0, done / _expectedLines));
}

@end
