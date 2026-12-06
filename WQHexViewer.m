//
//  WQHexViewer.m
//  WQ Files
//
//  GPL-3.0-or-later.
//

#import "WQHexViewer.h"
#import "WQHexViewerHelpers.h"
#import "WQTextRuns.h"
#import "WQAccess.h"
#import "WQCore.h"
#import "WQUI.h"
#import <sys/stat.h>
#import <errno.h>
#import <fcntl.h>
#import <string.h>
#import <unistd.h>

static const NSUInteger kPageSize = 4 * 1024;
static const NSUInteger kSearchChunk = 1024 * 1024;

static BOOL wqh_is_visible(UIViewController *host)
{
    if (!host.isViewLoaded || !host.view.window) return NO;
    UINavigationController *navigation = host.navigationController;
    return !navigation || navigation.visibleViewController == host;
}

// The editor's snapshot is the version dictionary sampled when it was opened
// (or returned by its last verified save). Every read opens one descriptor and
// checks it still is that file instance with that content stamp, so pages and
// search results can never come from a replacement file.
static BOOL wqh_stat_matches(const struct stat *st, NSDictionary<NSString *, NSNumber *> *version)
{
    return version && S_ISREG(st->st_mode)
        && [version[@"device"] isEqualToNumber:@(st->st_dev)]
        && [version[@"inode"] isEqualToNumber:@(st->st_ino)]
        && [version[@"size"] isEqualToNumber:@(st->st_size)]
        && [version[@"modifiedSeconds"] isEqualToNumber:@(st->st_mtimespec.tv_sec)]
        && [version[@"modifiedNanoseconds"] isEqualToNumber:@(st->st_mtimespec.tv_nsec)];
}

static NSString *wqh_errno_text(int err)
{
    return [NSString stringWithUTF8String:strerror(err)] ?: [NSString stringWithFormat:@"errno %d", err];
}

// A read-only descriptor for the snapshot's file instance, or -1. *changed is
// YES when the path now names a different instance or different content.
static int wqh_open_snapshot(NSString *path, NSDictionary<NSString *, NSNumber *> *version, BOOL *changed, NSString **error)
{
    if (changed) *changed = NO;
    int fd = open(path.fileSystemRepresentation, O_RDONLY | O_NOFOLLOW | O_NONBLOCK);
    if (fd < 0) { if (error) *error = wqh_errno_text(errno); return -1; }
    struct stat st;
    if (fstat(fd, &st) != 0 || !wqh_stat_matches(&st, version)) {
        close(fd);
        if (changed) *changed = YES;
        if (error) *error = WQLocalized(@"The file changed while it was being read. Open it again.");
        return -1;
    }
    return fd;
}

// The one range-read helper for pages and search: up to `length` bytes at
// `offset` from an already verified descriptor (fewer at the end of the file).
static NSData *wqh_pread(int fd, unsigned long long offset, NSUInteger length, NSString **error)
{
    NSMutableData *data = [NSMutableData dataWithLength:length];
    NSUInteger got = 0;
    while (got < length) {
        ssize_t n = pread(fd, (uint8_t *)data.mutableBytes + got, length - got, (off_t)(offset + got));
        if (n < 0 && errno == EINTR) continue;
        if (n < 0) { if (error) *error = wqh_errno_text(errno); return nil; }
        if (n == 0) break;
        got += (NSUInteger)n;
    }
    data.length = got;
    return data;
}

static void wqh_alert(UIViewController *host, NSString *title, NSString *message)
{
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!wqh_is_visible(host)) return;
        UIViewController *presented = host.presentedViewController;
        if (presented && ![presented isKindOfClass:UIAlertController.class]) return;
        void (^present)(void) = ^{
            if (!wqh_is_visible(host) || host.presentedViewController) return;
            UIAlertController *a = wq_alert_controller(title, message, UIAlertControllerStyleAlert);
            [a addAction:wq_alert_action(@"OK", UIAlertActionStyleDefault, nil)];
            [host presentViewController:a animated:YES completion:nil];
        };
        if (presented) [presented dismissViewControllerAnimated:YES completion:present];
        else present();
    });
}

@implementation WQHexViewController {
    NSString *_path;
    BOOL _readOnly;
    unsigned long long _size;
    unsigned long long _pageStart;
    NSData *_pageOriginal;
    NSData *_pageDisplay;
    NSArray<NSValue *> *_textRanges;
    NSUInteger _pageRequest;
    NSMutableDictionary<NSNumber *, NSNumber *> *_edits;   // offset -> new byte
    WQEditState *_editState;
    NSDictionary<NSString *, NSNumber *> *_version;
    unsigned long long _matchOffset;
    NSUInteger _matchLength;
    NSData *_lastSearchNeedle;
    NSUInteger _searchGeneration;
    WQScanCancellation *_searchCancel;
    NSString *_status;
    dispatch_queue_t _queue;         // initial snapshot, page reads, saves
    dispatch_queue_t _searchQueue;   // searches, so a long scan never blocks pages or saves
}

- (instancetype)initWithPath:(NSString *)path readOnly:(BOOL)readOnly
{
    if ((self = [super initWithStyle:UITableViewStyleInsetGrouped])) {
        _path = [path copy];
        _readOnly = readOnly;
        _edits = [NSMutableDictionary new];
        _editState = [WQEditState new];
        _queue = dispatch_queue_create("wqfiles.hex", DISPATCH_QUEUE_SERIAL);
        _searchQueue = dispatch_queue_create("wqfiles.hex.search",
            dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0));
        self.title = path.lastPathComponent;
    }
    return self;
}

- (void)dealloc
{
    [_searchCancel cancel];
}

- (void)viewDidLoad
{
    [super viewDidLoad];
    self.navigationItem.largeTitleDisplayMode = UINavigationItemLargeTitleDisplayModeNever;
    self.tableView.rowHeight = UITableViewAutomaticDimension;
    self.tableView.estimatedRowHeight = 48;
    __weak typeof(self) weakSelf = self;
    self.navigationItem.backAction = [UIAction actionWithHandler:^(UIAction *__unused a) { [weakSelf leave]; }];
    NSString *path = _path;
    dispatch_async(_queue, ^{
        // Size, identity and save version all come from one stat snapshot,
        // confirmed against an open descriptor. A replacement between the
        // stat and the open is retried, then refused, never mixed.
        NSDictionary<NSString *, NSNumber *> *version = nil;
        BOOL changed = NO;
        for (int attempt = 0; attempt < 3; attempt++) {
            version = wq_file_version(path);
            if (!version) break;
            int fd = wqh_open_snapshot(path, version, &changed, NULL);
            if (fd >= 0) close(fd);
            if (!changed) break;   // verified, or unreadable (page reads report that)
            version = nil;
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            self->_version = version;
            self->_size = version ? version[@"size"].unsignedLongLongValue : 0;

            if (!version || wq_permission_hint(path, YES)) self->_readOnly = YES;
            self->_status = version ? nil
                : changed ? WQLocalized(@"The file changed while it was being read. Open it again.")
                          : WQLocalized(@"Cannot open this file.");
            [self showPageAt:0];
        });
    });
    [self updateBar];
}

- (void)viewDidDisappear:(BOOL)animated
{
    [super viewDidDisappear:animated];
    [_searchCancel cancel];
    _searchCancel = nil;
    _searchGeneration++;
    _lastSearchNeedle = nil;
    _matchLength = 0;
    _status = nil;
}

- (void)updateBar
{
    NSString *size = [NSByteCountFormatter stringFromByteCount:(long long)_size countStyle:NSByteCountFormatterCountStyleFile];
    NSString *prompt = _status ?: WQLocalizedFormat(@"%@ · %llu bytes%@%@", size, _size,
                                   _edits.count ? WQLocalizedFormat(@" · %lu changed", (unsigned long)_edits.count) : @"",
                                   _editState.saving ? WQLocalized(@" · Saving…") : @"");
    self.navigationItem.prompt = prompt;
    NSMutableArray *items = [NSMutableArray array];
    if (!_readOnly) {
        UIBarButtonItem *save = [[UIBarButtonItem alloc] initWithTitle:WQLocalizedNullable(@"Save") style:wq_primary_button_style()
                                                                target:self action:@selector(save)];
        save.enabled = _edits.count > 0 && !_editState.saving;
        [items addObject:save];
    }
    __weak typeof(self) weakSelf = self;
    UIAction *discard = [UIAction actionWithTitle:WQLocalizedNullable(@"Discard Changes") image:[UIImage systemImageNamed:@"arrow.uturn.backward"] identifier:nil
                                      handler:^(UIAction *__unused a) { [weakSelf discard]; }];
    if (_editState.saving) discard.attributes = UIMenuElementAttributesDisabled;
    UIBarButtonItem *find = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemSearch
        target:self action:@selector(promptFind)];
    find.enabled = _size != 0;
    [items addObject:find];
    [items addObject:[[UIBarButtonItem alloc] initWithImage:[UIImage systemImageNamed:@"ellipsis.circle"]
        menu:[UIMenu menuWithChildren:@[discard]]]];
    if (_size > kPageSize) {
        UISegmentedControl *pages = [[UISegmentedControl alloc] initWithItems:@[
            [UIImage systemImageNamed:@"chevron.backward"], [UIImage systemImageNamed:@"chevron.forward"]]];
        pages.momentary = YES;
        [pages setEnabled:_pageStart > 0 forSegmentAtIndex:0];
        [pages setEnabled:_pageStart + kPageSize < _size forSegmentAtIndex:1];
        [pages addTarget:self action:@selector(turnPage:) forControlEvents:UIControlEventValueChanged];
        self.navigationItem.titleView = pages;
    }
    self.navigationItem.rightBarButtonItems = items;
}

- (void)turnPage:(UISegmentedControl *)control
{
    unsigned long long next = control.selectedSegmentIndex == 0 ? _pageStart - kPageSize : _pageStart + kPageSize;
    [self showPageAt:next];
}

- (void)showPageAt:(unsigned long long)offset
{
    _pageStart = offset / kPageSize * kPageSize;
    NSUInteger request = ++_pageRequest;
    unsigned long long start = _pageStart;
    _pageOriginal = nil;
    _textRanges = nil;
    [self.tableView reloadData];
    [self updateBar];
    if (!_version || !_size) return;
    NSDictionary *version = _version;
    NSString *path = _path;
    dispatch_async(_queue, ^{
        NSString *error = nil;
        int fd = wqh_open_snapshot(path, version, NULL, &error);
        NSData *data = fd >= 0 ? wqh_pread(fd, start, kPageSize + 3, &error) : nil;
        if (fd >= 0) close(fd);
        dispatch_async(dispatch_get_main_queue(), ^{
            if (request != self->_pageRequest) return;
            self->_pageOriginal = data;
            if (!data) self->_status = error;
            [self rebuildPage];
            NSUInteger local = (NSUInteger)(offset - start);
            for (NSUInteger i = 0; i < self->_textRanges.count; i++) {
                if (NSMaxRange(self->_textRanges[i].rangeValue) > local) {
                    [self.tableView scrollToRowAtIndexPath:[NSIndexPath indexPathForRow:(NSInteger)i inSection:0]
                                          atScrollPosition:UITableViewScrollPositionTop animated:NO];
                    break;
                }
            }
        });
    });
}

- (void)rebuildPage
{
    NSMutableData *data = [_pageOriginal mutableCopy];
    uint8_t *bytes = data.mutableBytes;
    for (NSUInteger i = 0; i < data.length; i++) {
        NSNumber *change = _edits[@(_pageStart + i)];
        if (change) bytes[i] = change.unsignedCharValue;
    }
    _pageDisplay = data;
    NSMutableArray *ranges = [NSMutableArray array];
    NSUInteger end = MIN(data.length, kPageSize);
    for (size_t cursor = 0; cursor < end;) {
        size_t n = WQNextTextRun(bytes, data.length, end, &cursor, 256);
        if (!n) break;
        [ranges addObject:[NSValue valueWithRange:NSMakeRange(cursor, n)]];
        cursor += n;
    }
    _textRanges = ranges;
    [self.tableView reloadData];
    [self updateBar];
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section
{
    return (NSInteger)_textRanges.count;
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section
{
    if (!_version) return _status;
    if (!_size || (_pageOriginal && !_textRanges.count)) return NSLocalizedString(@"No readable text on this page.", nil);
    return nil;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath
{
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"text"]
        ?: [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:@"text"];
    NSRange range = _textRanges[(NSUInteger)indexPath.row].rangeValue;
    NSData *slice = [_pageDisplay subdataWithRange:range];
    UIListContentConfiguration *content = [UIListContentConfiguration cellConfiguration];
    content.text = [[NSString alloc] initWithData:slice encoding:NSUTF8StringEncoding];
    content.textProperties.numberOfLines = 0;
    if (![slice isEqualToData:[_pageOriginal subdataWithRange:range]]) content.textProperties.color = UIColor.systemOrangeColor;
    cell.contentConfiguration = content;
    unsigned long long start = _pageStart + range.location;
    BOOL match = _matchLength && start < _matchOffset + _matchLength && _matchOffset < start + range.length;
    UIBackgroundConfiguration *background = [UIBackgroundConfiguration listCellConfiguration];
    if (match) background.backgroundColor = [UIColor.systemYellowColor colorWithAlphaComponent:0.28];
    cell.backgroundConfiguration = background;
    cell.accessoryType = _readOnly ? UITableViewCellAccessoryNone : UITableViewCellAccessoryDisclosureIndicator;
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath
{
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (_readOnly || _editState.saving) return;
    NSRange range = _textRanges[(NSUInteger)indexPath.row].rangeValue;
    unsigned long long start = _pageStart + range.location;
    NSData *original = [_pageOriginal subdataWithRange:range];
    NSString *current = [[NSString alloc] initWithData:[_pageDisplay subdataWithRange:range] encoding:NSUTF8StringEncoding];
    NSString *hint = [NSString stringWithFormat:NSLocalizedString(@"Use exactly %lu UTF-8 bytes.", nil), (unsigned long)range.length];
    UIAlertController *a = wq_alert_controller(@"Edit", WQVerbatim(hint), UIAlertControllerStyleAlert);
    [a addTextFieldWithConfigurationHandler:^(UITextField *f) {
        f.text = current;
        f.autocapitalizationType = UITextAutocapitalizationTypeNone;
        f.autocorrectionType = UITextAutocorrectionTypeNo;
        f.smartQuotesType = UITextSmartQuotesTypeNo;
        f.smartDashesType = UITextSmartDashesTypeNo;
    }];
    [a addAction:wq_alert_action(@"Cancel", UIAlertActionStyleCancel, nil)];
    __weak UIAlertController *weakAlert = a;
    [a addAction:wq_alert_action(@"Set", UIAlertActionStyleDefault, ^(UIAlertAction *__unused action) {
        NSData *replacement = [weakAlert.textFields.firstObject.text dataUsingEncoding:NSUTF8StringEncoding];
        if (replacement.length != range.length) { wqh_alert(self, @"Not changed", WQVerbatim(hint)); return; }
        const uint8_t *old = original.bytes, *next = replacement.bytes;
        for (NSUInteger i = 0; i < range.length; i++) {
            if (old[i] == next[i]) [self->_edits removeObjectForKey:@(start + i)];
            else self->_edits[@(start + i)] = @(next[i]);
        }
        [self->_editState noteChange];
        [self resetSearch];
        [self rebuildPage];
    })];
    [self presentViewController:a animated:YES completion:nil];
}

- (void)resetSearch
{
    [_searchCancel cancel];
    _searchGeneration++;
    _lastSearchNeedle = nil;
    _matchLength = 0;
    _status = nil;
}

#pragma mark Save, discard, leave

- (BOOL)wq_needsLeaveConfirmation
{
    return _edits.count > 0 || _editState.saving;
}

- (NSDictionary<NSNumber *, NSData *> *)runs
{
    NSMutableDictionary *runs = [NSMutableDictionary new];
    NSArray *offsets = [_edits.allKeys sortedArrayUsingSelector:@selector(compare:)];
    unsigned long long runStart = 0;
    NSMutableData *run = nil;
    for (NSNumber *o in offsets) {
        unsigned long long off = o.unsignedLongLongValue;
        uint8_t b = (uint8_t)_edits[o].intValue;
        if (run && off == runStart + run.length) { [run appendBytes:&b length:1]; continue; }
        if (run) runs[@(runStart)] = run;
        runStart = off;
        run = [NSMutableData dataWithBytes:&b length:1];
    }
    if (run) runs[@(runStart)] = run;
    return runs;
}

- (BOOL)blockWhileSaving
{
    if (!_editState.saving) return NO;
    wqh_alert(self, @"Save in progress", @"Wait for the save to finish before leaving or changing these edits.");
    return YES;
}

- (void)save
{
    if (!_edits.count || [self blockWhileSaving]) return;
    if (!_version) {
        wqh_alert(self, @"Save unavailable", @"The file version could not be verified. Close and reopen it before saving.");
        return;
    }
    NSDictionary *runs = [self runs];
    UIAlertController *a = wq_alert_controller(@"Save changes?", WQVerbatim(WQLocalizedFormat(@"%lu bytes in %@ are overwritten in place. The current file is backed up first.", (unsigned long)_edits.count, _path)), UIAlertControllerStyleAlert);
    [a addAction:wq_alert_action(@"Cancel", UIAlertActionStyleCancel, nil)];
    [a addAction:wq_alert_action(@"Save", UIAlertActionStyleDestructive, ^(UIAlertAction *__unused x) {
        NSDictionary *expectedVersion = [self->_version copy];
        if (!expectedVersion) {
            wqh_alert(self, @"Save unavailable", @"The file version could not be verified. Close and reopen it before saving.");
            return;
        }
        NSUInteger savedRevision = [self->_editState beginSave];
        [self updateBar];
        NSString *path = self->_path;
        dispatch_async(self->_queue, ^{
            NSString *error = nil;
            NSDictionary *savedVersion = nil;
            int writable = open(path.fileSystemRepresentation, O_WRONLY | O_NOFOLLOW | O_NONBLOCK);
            BOOL ok = writable >= 0 && wq_patch_if_unchanged_get_version(path, runs, expectedVersion, &savedVersion, &error);
            if (writable >= 0) close(writable);
            dispatch_async(dispatch_get_main_queue(), ^{
                [self->_editState finishSave:ok revision:savedRevision];
                if (!ok) {
                    [self updateBar];
                    NSString *reason = error ?: wq_permission_hint(path, YES);
                    wqh_alert(self, @"Save failed", reason ? WQVerbatim(reason) : @"Unknown error");
                    return;
                }
                self->_version = savedVersion;
                self->_status = nil;
                if (self->_editState.revision == savedRevision) [self->_edits removeAllObjects];
                [self resetSearch];
                [self showPageAt:self->_pageStart];
            });
        });
    })];
    [self presentViewController:a animated:YES completion:nil];
}

- (void)discard
{
    if ([self blockWhileSaving]) return;
    [_edits removeAllObjects];
    [_editState discard];
    [self resetSearch];
    [self rebuildPage];
}

// Home button: ask before throwing away unsaved changes.
- (void)confirmLeaveThen:(void (^)(void))proceed
{
    if ([self blockWhileSaving]) return;
    if (!_edits.count) { proceed(); return; }
    UIAlertController *a = wq_alert_controller(@"Discard changes?", @"Your byte changes have not been saved.", UIAlertControllerStyleAlert);
    [a addAction:wq_alert_action(@"Keep Editing", UIAlertActionStyleCancel, nil)];
    [a addAction:wq_alert_action(@"Discard", UIAlertActionStyleDestructive, ^(UIAlertAction *__unused x) {
        [self->_edits removeAllObjects];
        [self->_editState discard];
        proceed();
    })];
    [self presentViewController:a animated:YES completion:nil];
}

- (void)leave
{
    [self confirmLeaveThen:^{
        [self.navigationController popViewControllerAnimated:YES];
    }];
}

#pragma mark Navigation and search

- (void)promptFind
{
    UIAlertController *a = wq_alert_controller(@"Find Text", nil, UIAlertControllerStyleAlert);
    [a addTextFieldWithConfigurationHandler:^(UITextField *f) {
        f.placeholder = WQLocalized(@"Search");
        if (self->_lastSearchNeedle) f.text = [[NSString alloc] initWithData:self->_lastSearchNeedle encoding:NSUTF8StringEncoding];
        f.autocapitalizationType = UITextAutocapitalizationTypeNone;
        f.autocorrectionType = UITextAutocorrectionTypeNo;
    }];
    [a addAction:wq_alert_action(@"Cancel", UIAlertActionStyleCancel, nil)];
    [a addAction:wq_alert_action(@"Find", UIAlertActionStyleDefault, ^(UIAlertAction *__unused x) {
        NSString *t = a.textFields.firstObject.text ?: @"";
        if (!WQHexSearchInputWithinLimit(t)) {
            wqh_alert(self, @"Search too large", @"Use at most 1 MiB of UTF-8 search input.");
            return;
        }
        NSData *needle = [t dataUsingEncoding:NSUTF8StringEncoding];
        if (needle.length == 0) { wqh_alert(self, @"Nothing to find", @"Enter some text."); return; }
        BOOL sameNeedle = self->_lastSearchNeedle && [self->_lastSearchNeedle isEqualToData:needle];
        unsigned long long from = sameNeedle && self->_matchLength ? self->_matchOffset + 1 : 0;
        if (!sameNeedle) self->_matchLength = 0;
        self->_lastSearchNeedle = [needle copy];
        [self search:needle from:from];
    })];
    [self presentViewController:a animated:YES completion:nil];
}

- (void)search:(NSData *)needle from:(unsigned long long)from
{
    NSUInteger generation = ++_searchGeneration;
    [_searchCancel cancel];   // a newer query stops the older scan after its current chunk
    WQScanCancellation *cancel = [WQScanCancellation new];
    _searchCancel = cancel;
    _status = WQLocalized(@"Searching…");
    [self updateBar];
    NSString *path = _path;
    NSDictionary *version = _version;
    unsigned long long size = _size;
    NSDictionary *edits = [_edits copy];
    NSArray<NSNumber *> *offsets = [edits.allKeys sortedArrayUsingSelector:@selector(compare:)];
    NSUInteger requestLength = kSearchChunk + needle.length - 1;
    dispatch_async(_searchQueue, ^{
        unsigned long long found = ULLONG_MAX;
        NSString *error = nil;
        int fd = -1;
        if (!cancel.cancelled && from < size) fd = wqh_open_snapshot(path, version, NULL, &error);
        NSUInteger index = 0;
        for (unsigned long long pos = from; fd >= 0 && pos < size && found == ULLONG_MAX; ) {
            if (cancel.cancelled) break;
            @autoreleasepool {
                NSUInteger length = (NSUInteger)MIN((unsigned long long)requestLength, size - pos);
                NSData *chunk = wqh_pread(fd, pos, length, &error);
                if (cancel.cancelled || !chunk || chunk.length < needle.length) break;
                while (index < offsets.count && offsets[index].unsignedLongLongValue < pos) index++;
                if (index < offsets.count && offsets[index].unsignedLongLongValue < pos + chunk.length) {
                    NSMutableData *merged = [chunk mutableCopy];
                    uint8_t *bytes = merged.mutableBytes;
                    for (NSUInteger j = index; j < offsets.count; j++) {
                        NSNumber *off = offsets[j];
                        if (off.unsignedLongLongValue >= pos + chunk.length) break;
                        bytes[off.unsignedLongLongValue - pos] = [edits[off] unsignedCharValue];
                    }
                    chunk = merged;
                }
                NSRange r = [chunk rangeOfData:needle options:0 range:NSMakeRange(0, chunk.length)];
                if (r.location != NSNotFound) found = pos + r.location;
            }
            if (size - pos <= kSearchChunk) break;
            pos += kSearchChunk;
        }
        if (fd >= 0) close(fd);
        BOOL cancelled = cancel.cancelled;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (cancelled || generation != self->_searchGeneration || !wqh_is_visible(self)) return;
            if (self->_searchCancel == cancel) self->_searchCancel = nil;
            self->_status = nil;
            [self updateBar];
            if (found == ULLONG_MAX) {
                self->_matchLength = 0;
                [self.tableView reloadData];
                wqh_alert(self, @"Not found", WQVerbatim(error ?: WQLocalizedFormat(@"No match after offset 0x%llx.", from)));
                return;
            }
            self->_matchOffset = found;
            self->_matchLength = needle.length;
            [self.tableView reloadData];
            [self showPageAt:found];
        });
    });
}

@end
