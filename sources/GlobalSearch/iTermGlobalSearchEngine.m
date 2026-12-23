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

const NSUInteger iTermGlobalSearchDefaultMaxResultsPerSession = 1000;
const NSUInteger iTermGlobalSearchDefaultMaxTotalResults = 10000;

static const NSUInteger iTermGlobalSearchMaxConsumeBatchSize = 128;

static NSUInteger iTermGlobalSearchMatchCountForItem(id<iTermGlobalSearchResultProtocol> item) {
    if ([item isKindOfClass:[iTermGlobalSearchFoldGroup class]]) {
        return ((iTermGlobalSearchFoldGroup *)item).results.count;
    }
    return 1;
}

@implementation iTermGlobalSearchEngine {
    NSTimer *_timer;
    NSMutableArray<id<iTermGlobalSearchEngineCursorProtocol>> *_cursors;
    NSUInteger _retiredLines;
    NSUInteger _expectedLines;
    BOOL _stopped;
    NSUInteger _totalResultCount;
    NSMutableDictionary<NSString *, NSNumber *> *_resultCountsBySessionGUID;
    NSMutableSet<NSString *> *_truncatedSessionGUIDs;
}

- (instancetype)initWithQuery:(NSString *)query
                     sessions:(NSArray<PTYSession *> *)sessions
                         mode:(iTermFindMode)mode
                      handler:(void (^)(PTYSession *,
                                        NSArray<id<iTermGlobalSearchResultProtocol>> *,
                                        double))handler {
    return [self initWithQuery:query
                      sessions:sessions
                          mode:mode
          maxResultsPerSession:iTermGlobalSearchDefaultMaxResultsPerSession
               maxTotalResults:iTermGlobalSearchDefaultMaxTotalResults
                       handler:handler];
}

- (instancetype)initWithQuery:(NSString *)query
                     sessions:(NSArray<PTYSession *> *)sessions
                         mode:(iTermFindMode)mode
         maxResultsPerSession:(NSUInteger)maxResultsPerSession
              maxTotalResults:(NSUInteger)maxTotalResults
                      handler:(void (^)(PTYSession *,
                                        NSArray<id<iTermGlobalSearchResultProtocol>> *,
                                        double))handler {
    self = [super init];
    if (self) {
        _query = [query copy];
        _handler = [handler copy];
        _mode = mode;
        _maxResultsPerSession = maxResultsPerSession;
        _maxTotalResults = maxTotalResults;
        _resultCountsBySessionGUID = [NSMutableDictionary dictionary];
        _truncatedSessionGUIDs = [NSMutableSet set];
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

- (BOOL)didTruncateResults {
    return _truncatedSessionGUIDs.count > 0;
}

- (BOOL)didTruncateResultsForSessionGUID:(NSString *)guid {
    if (!guid) {
        return NO;
    }
    return [_truncatedSessionGUIDs containsObject:guid];
}

- (NSUInteger)remainingBudgetForSessionGUID:(NSString *)guid {
    NSUInteger perSessionRemaining = NSUIntegerMax;
    if (_maxResultsPerSession > 0 && guid != nil) {
        const NSUInteger existing = _resultCountsBySessionGUID[guid].unsignedIntegerValue;
        perSessionRemaining = existing < _maxResultsPerSession ? (_maxResultsPerSession - existing) : 0;
    }
    NSUInteger totalRemaining = NSUIntegerMax;
    if (_maxTotalResults > 0) {
        totalRemaining = _totalResultCount < _maxTotalResults ? (_maxTotalResults - _totalResultCount) : 0;
    }
    return MIN(perSessionRemaining, totalRemaining);
}

- (NSArray<id<iTermGlobalSearchResultProtocol>> *)trimResults:(NSArray<id<iTermGlobalSearchResultProtocol>> *)results
                                                     toBudget:(NSUInteger)budget
                                                   matchCount:(NSUInteger *)matchCountOut
                                                  didTruncate:(BOOL *)didTruncateOut {
    NSUInteger used = 0;
    BOOL truncated = NO;
    NSMutableArray<id<iTermGlobalSearchResultProtocol>> *kept = nil;

    for (NSUInteger i = 0; i < results.count; i++) {
        id<iTermGlobalSearchResultProtocol> item = results[i];
        const NSUInteger itemCount = iTermGlobalSearchMatchCountForItem(item);
        if (budget == NSUIntegerMax || (used <= budget && itemCount <= budget - used)) {
            used += itemCount;
            if (kept) {
                [kept addObject:item];
            }
            continue;
        }
        truncated = YES;
        if (!kept) {
            kept = [[results subarrayWithRange:NSMakeRange(0, i)] mutableCopy];
        }
        const NSUInteger remaining = budget - used;
        if (remaining > 0 && [item isKindOfClass:[iTermGlobalSearchFoldGroup class]]) {
            iTermGlobalSearchFoldGroup *group = (iTermGlobalSearchFoldGroup *)item;
            NSArray<iTermGlobalFoldSearchResult *> *groupResults = group.results;
            const NSUInteger take = MIN(remaining, groupResults.count);
            NSDictionary<NSAttributedStringKey, id> *attrs = nil;
            if (group.snippet.length > 0) {
                attrs = [group.snippet attributesAtIndex:0 effectiveRange:NULL];
            } else {
                attrs = @{ NSFontAttributeName: [NSFont systemFontOfSize:[NSFont systemFontSize]] };
            }
            NSString *trimmedLabel = [NSString localizedStringWithFormat:
                NSLocalizedStringWithDefaultValue(@"GlobalSearch.FoldedRegionMatches",
                                                  nil,
                                                  [NSBundle mainBundle],
                                                  @"Folded region (%ld matches)",
                                                  @"Label for a folded region of search results; %ld is the number of matches"),
                (long)take];
            NSAttributedString *trimmedSnippet = [[NSAttributedString alloc] initWithString:trimmedLabel
                                                                                 attributes:attrs];
            iTermGlobalSearchFoldGroup *trimmedGroup =
                [[iTermGlobalSearchFoldGroup alloc] initWithSession:group.session
                                                            snippet:trimmedSnippet];
            for (NSUInteger j = 0; j < take; j++) {
                [trimmedGroup addResult:groupResults[j]];
            }
            [kept addObject:trimmedGroup];
            used += take;
        }
        break;
    }

    if (matchCountOut) {
        *matchCountOut = used;
    }
    if (didTruncateOut) {
        *didTruncateOut = truncated;
    }
    return kept ?: results;
}

- (void)cancelRemainingCursorsForSessionGUID:(NSString *)guid {
    if (!guid) {
        return;
    }
    NSMutableIndexSet *toRemove = [NSMutableIndexSet indexSet];
    [_cursors enumerateObjectsUsingBlock:^(id<iTermGlobalSearchEngineCursorProtocol> cursor, NSUInteger idx, BOOL *stop) {
        if ([cursor.session.guid isEqualToString:guid]) {
            [cursor cancel];
            [toRemove addIndex:idx];
        }
    }];
    [_cursors removeObjectsAtIndexes:toRemove];
}

- (BOOL)handleResults:(NSArray<id<iTermGlobalSearchResultProtocol>> *)results
              retired:(NSUInteger)retired
            forCursor:(id<iTermGlobalSearchEngineCursorProtocol>)cursor {
    if (_stopped) {
        return NO;
    }
    _retiredLines += retired;
    NSString *guid = cursor.session.guid;
    const NSUInteger budget = [self remainingBudgetForSessionGUID:guid];

    NSUInteger deliveredCount = 0;
    BOOL batchTruncated = NO;
    NSArray<id<iTermGlobalSearchResultProtocol>> *toDeliver =
        [self trimResults:results toBudget:budget matchCount:&deliveredCount didTruncate:&batchTruncated];

    if (guid && deliveredCount > 0) {
        const NSUInteger previous = _resultCountsBySessionGUID[guid].unsignedIntegerValue;
        _resultCountsBySessionGUID[guid] = @(previous + deliveredCount);
    }
    _totalResultCount += deliveredCount;

    if (batchTruncated && guid) {
        [_truncatedSessionGUIDs addObject:guid];
    }

    if (toDeliver.count > 0 || results.count == 0 || batchTruncated) {
        self.handler(cursor.session, toDeliver, [self progressIncludingCursor:cursor]);
    }

    if (batchTruncated) {
        [cursor cancel];
        if (_maxTotalResults > 0 && _totalResultCount >= _maxTotalResults) {
            for (id<iTermGlobalSearchEngineCursorProtocol> other in _cursors) {
                if (other.session.guid) {
                    [_truncatedSessionGUIDs addObject:other.session.guid];
                }
            }
            [self stop];
            return NO;
        }
        [self cancelRemainingCursorsForSessionGUID:guid];
        return NO;
    }
    return !_stopped;
}

- (void)drain:(id<iTermGlobalSearchEngineCursorProtocol>)cursor {
    if (_stopped) {
        return;
    }
    [cursor drainFully:^(NSArray<id<iTermGlobalSearchResultProtocol>> *results, NSUInteger retired) {
        [self handleResults:results retired:retired forCursor:cursor];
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

    NSString *guid = cursor.session.guid;
    const NSUInteger budget = [self remainingBudgetForSessionGUID:guid];
    if ([cursor isKindOfClass:[iTermGlobalSearchEngineCursor class]]) {
        iTermGlobalSearchEngineCursor *screenCursor = (iTermGlobalSearchEngineCursor *)cursor;
        // Request at most one match past the remaining result limit so truncation is detected
        // without allocating excess ResilientCoordinate instances or snippets.
        if (budget == NSUIntegerMax) {
            screenCursor.searchEngine.maxConsumeCount = iTermGlobalSearchMaxConsumeBatchSize;
        } else {
            const NSUInteger probeLimit = budget < NSUIntegerMax ? budget + 1 : NSUIntegerMax;
            screenCursor.searchEngine.maxConsumeCount = MIN(iTermGlobalSearchMaxConsumeBatchSize, probeLimit);
        }
    }

    __block BOOL keepGoing = YES;
    const BOOL more = [cursor consumeAvailable:^(NSArray<id<iTermGlobalSearchResultProtocol>> *results, NSUInteger retired) {
        keepGoing = [self handleResults:results retired:retired forCursor:cursor];
    }];
    if (_stopped) {
        return;
    }
    if (!keepGoing) {
        if (_cursors.count == 0) {
            [self stop];
        }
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
