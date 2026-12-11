//
//  WQHexViewer.m
//  WQ Files
//
//  GPL-3.0-or-later.
//

#import "WQHexViewer.h"
#import "WQHexViewerHelpers.h"
#import "WQTextRuns.h"
#import "WQPlistRows.h"
#import "WQAccess.h"
#import "WQCore.h"
#import "WQUI.h"
#import <sys/stat.h>
#import <errno.h>
#import <fcntl.h>
#import <string.h>
#import <unistd.h>

enum { WQHexReadSize = 4 * 1024, WQHexRowSize = 8, WQHexWindowRows = 4096, WQHexTextWindow = 32 * 1024 };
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

@interface WQHexTextRun : NSObject
@property (nonatomic) unsigned long long offset;
@property (nonatomic, strong) NSData *originalBytes;
@property (nonatomic, copy) NSString *text;
@end

@implementation WQHexTextRun
@end

@implementation WQHexViewController {
    NSString *_path;
    BOOL _readOnly;
    unsigned long long _size;
    unsigned long long _firstRow;
    BOOL _movingWindow;
    BOOL _showText, _loadingText;
    unsigned long long _textStart;
    NSUInteger _textGeneration;
    NSArray<WQHexTextRun *> *_textRuns;
    NSCache<NSNumber *, NSData *> *_blocks;
    NSMutableSet<NSNumber *> *_pendingBlocks;
    NSUInteger _readGeneration;
    BOOL _readFailed;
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
        _showText = YES;
        _edits = [NSMutableDictionary new];
        _blocks = [NSCache new];
        _blocks.countLimit = 16;
        _pendingBlocks = [NSMutableSet new];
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
    _showText = !self.prefersRawBytes;
    [self updateRowHeight];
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
            [self.tableView reloadData];
            [self updateBar];
            if (self->_showText && self->_size) [self loadTextAtOffset:0];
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

- (void)updateRowHeight
{
    CGFloat height = WQEditorFont(UIFontWeightRegular, YES, NO).lineHeight;
    self.tableView.rowHeight = _showText ? UITableViewAutomaticDimension : MAX(40, height * 2 + 14);
    self.tableView.estimatedRowHeight = _showText ? 42 : 0;
}

- (void)loadTextAtOffset:(unsigned long long)target
{
    if (!_version || target >= _size) return;
    unsigned long long start = target - target % WQHexTextWindow;
    _textStart = start;
    _loadingText = YES;
    NSUInteger generation = ++_textGeneration;
    NSUInteger count = (NSUInteger)MIN((unsigned long long)WQHexTextWindow, _size - start);
    NSUInteger length = (NSUInteger)MIN((unsigned long long)count + 3, _size - start);
    NSString *path = _path;
    NSDictionary *version = _version;
    NSDictionary<NSNumber *, NSNumber *> *edits = [_edits copy];
    [self updateBar];
    dispatch_async(_queue, ^{
        NSString *error = nil;
        int fd = wqh_open_snapshot(path, version, NULL, &error);
        NSData *original = fd >= 0 ? wqh_pread(fd, start, length, &error) : nil;
        if (fd >= 0) close(fd);
        NSMutableArray<WQHexTextRun *> *runs = [NSMutableArray array];
        if (original.length == length) {
            NSMutableData *display = [original mutableCopy];
            uint8_t *bytes = display.mutableBytes;
            [edits enumerateKeysAndObjectsUsingBlock:^(NSNumber *offset, NSNumber *value, BOOL *__unused stop) {
                unsigned long long at = offset.unsignedLongLongValue;
                if (at >= start && at - start < length) bytes[at - start] = value.unsignedCharValue;
            }];
            for (size_t cursor = 0; cursor < count;) {
                size_t size = WQNextTextRun(bytes, length, count, &cursor, 96);
                if (!size) break;
                NSRange range = NSMakeRange(cursor, size);
                NSString *text = [[NSString alloc] initWithBytes:bytes + cursor length:size encoding:NSUTF8StringEncoding];
                cursor += size;
                if (text.length < 4 || [text rangeOfCharacterFromSet:NSCharacterSet.alphanumericCharacterSet].location == NSNotFound) continue;
                WQHexTextRun *run = [WQHexTextRun new];
                run.offset = start + range.location;
                run.originalBytes = [original subdataWithRange:range];
                run.text = text;
                [runs addObject:run];
            }
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            if (generation != self->_textGeneration || !self->_showText) return;
            self->_loadingText = NO;
            if (original.length != length) {
                self->_readFailed = YES;
                self->_status = error ?: WQLocalized(@"Cannot open this file.");
            }
            self->_textRuns = runs;
            [self.tableView reloadData];
            [self updateBar];
            NSUInteger selected = [runs indexOfObjectPassingTest:^BOOL(WQHexTextRun *run, NSUInteger idx, BOOL *stop) {
                (void)idx;
                (void)stop;
                return run.offset + run.originalBytes.length > target;
            }];
            if (selected != NSNotFound) [self.tableView scrollToRowAtIndexPath:[NSIndexPath indexPathForRow:(NSInteger)selected inSection:0]
                atScrollPosition:UITableViewScrollPositionTop animated:NO];
        });
    });
}

- (void)toggleTextDisplay
{
    if ([self blockWhileSaving]) return;
    _showText = !_showText;
    ++_textGeneration;
    _loadingText = NO;
    [self updateRowHeight];
    if (_showText) {
        unsigned long long offset = (_firstRow + (unsigned long long)MAX(0, self.tableView.indexPathsForVisibleRows.firstObject.row)) * WQHexRowSize;
        _textRuns = nil;
        [self.tableView reloadData];
        [self loadTextAtOffset:offset];
    } else {
        [self.tableView reloadData];
        [self revealOffset:_textStart];
    }
    [self updateBar];
}

- (void)updateBar
{
    NSString *size = [NSByteCountFormatter stringFromByteCount:(long long)_size countStyle:NSByteCountFormatterCountStyleFile];
    NSString *prompt = _status ?: WQLocalizedFormat(@"%@%@%@", size,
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
    UIAction *go = [UIAction actionWithTitle:WQLocalizedNullable(@"Go to Offset…") image:[UIImage systemImageNamed:@"arrow.down.to.line"] identifier:nil
                                    handler:^(UIAction *__unused a) { [weakSelf promptOffset]; }];
    if (!_size) go.attributes = UIMenuElementAttributesDisabled;
    UIBarButtonItem *find = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemSearch
        target:self action:@selector(promptFind)];
    find.enabled = _size != 0;
    [items addObject:find];
    UIAction *mode = [UIAction actionWithTitle:WQLocalized(_showText ? @"Show Bytes" : @"Show Text")
        image:[UIImage systemImageNamed:_showText ? @"number" : @"text.alignleft"] identifier:nil
        handler:^(UIAction *__unused action) { [weakSelf toggleTextDisplay]; }];
    NSMutableArray<UIMenuElement *> *options = [NSMutableArray arrayWithArray:@[mode, go, discard, WQEditorFontMenu(^{
        [weakSelf updateRowHeight];
        [weakSelf.tableView reloadData];
    })]];
    if (_showText && _size) {
        unsigned long long start = _textStart;
        UIAction *previous = [UIAction actionWithTitle:WQLocalized(@"Previous Page") image:[UIImage systemImageNamed:@"chevron.left"] identifier:nil
            handler:^(UIAction *__unused action) { [weakSelf loadTextAtOffset:start - WQHexTextWindow]; }];
        UIAction *next = [UIAction actionWithTitle:WQLocalized(@"Next Page") image:[UIImage systemImageNamed:@"chevron.right"] identifier:nil
            handler:^(UIAction *__unused action) { [weakSelf loadTextAtOffset:start + WQHexTextWindow]; }];
        if (!start) previous.attributes = UIMenuElementAttributesDisabled;
        if (start + WQHexTextWindow >= _size) next.attributes = UIMenuElementAttributesDisabled;
        [options addObject:[UIMenu menuWithTitle:@"" image:nil identifier:nil options:UIMenuOptionsDisplayInline children:@[previous, next]]];
    }
    [items addObject:[[UIBarButtonItem alloc] initWithImage:[UIImage systemImageNamed:@"ellipsis.circle"]
        menu:[UIMenu menuWithChildren:options]]];
    self.navigationItem.rightBarButtonItems = items;
}

- (NSData *)originalBytesAtOffset:(unsigned long long)offset
{
    unsigned long long start = offset / WQHexReadSize * WQHexReadSize;
    NSNumber *key = @(start);
    NSData *block = [_blocks objectForKey:key];
    if (block) {
        NSUInteger local = (NSUInteger)(offset - start);
        return [block subdataWithRange:NSMakeRange(local, MIN(WQHexRowSize, block.length - local))];
    }
    if (_readFailed || _editState.saving || [_pendingBlocks containsObject:key]) return nil;
    [_pendingBlocks addObject:key];
    NSUInteger generation = _readGeneration;
    NSUInteger count = (NSUInteger)MIN(WQHexReadSize, _size - start);
    NSDictionary *version = _version;
    NSString *path = _path;
    dispatch_async(_queue, ^{
        NSString *error = nil;
        int fd = wqh_open_snapshot(path, version, NULL, &error);
        NSData *data = fd >= 0 ? wqh_pread(fd, start, count, &error) : nil;
        if (fd >= 0) close(fd);
        dispatch_async(dispatch_get_main_queue(), ^{
            if (generation != self->_readGeneration) return;
            [self->_pendingBlocks removeObject:key];
            if (data.length != count) {
                self->_readFailed = YES;
                self->_status = error ?: WQLocalized(@"The file changed while it was being read. Open it again.");
                [self updateBar];
                return;
            }
            [self->_blocks setObject:data forKey:key];
            NSMutableArray<NSIndexPath *> *rows = [NSMutableArray array];
            for (NSIndexPath *visible in self.tableView.indexPathsForVisibleRows) {
                unsigned long long offset = (self->_firstRow + (unsigned long long)visible.row) * WQHexRowSize;
                if (offset >= start && offset < start + count) [rows addObject:visible];
            }
            [self.tableView reconfigureRowsAtIndexPaths:rows];
        });
    });
    return nil;
}

- (NSData *)displayBytes:(NSData *)original atOffset:(unsigned long long)start
{
    if (!_edits.count) return original;
    NSMutableData *data = [original mutableCopy];
    uint8_t *bytes = data.mutableBytes;
    for (NSUInteger i = 0; i < data.length; i++) {
        NSNumber *edit = _edits[@(start + i)];
        if (edit) bytes[i] = edit.unsignedCharValue;
    }
    return data;
}

- (unsigned long long)rowCount
{
    return _size / WQHexRowSize + (_size % WQHexRowSize != 0);
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section
{
    return _showText ? (NSInteger)_textRuns.count : (NSInteger)MIN(WQHexWindowRows, self.rowCount - _firstRow);
}

- (void)scrollViewDidScroll:(UIScrollView *)scrollView
{
    if (_showText || _movingWindow || (!scrollView.dragging && !scrollView.decelerating)) return;
    unsigned long long count = self.rowCount;
    if (count <= WQHexWindowRows) return;
    CGFloat top = scrollView.contentOffset.y + scrollView.adjustedContentInset.top;
    CGFloat bottom = scrollView.contentOffset.y + scrollView.bounds.size.height - scrollView.adjustedContentInset.bottom;
    CGFloat threshold = self.tableView.rowHeight * 4;
    unsigned long long next = _firstRow;
    if (_firstRow && top < threshold)
        next -= MIN(next, WQHexWindowRows / 2);
    else if (bottom + threshold > scrollView.contentSize.height)
        next = MIN(_firstRow + WQHexWindowRows / 2, count - WQHexWindowRows);
    if (next == _firstRow) return;
    // Shift the backing window, keeping the same file offset onscreen.
    // UIKit never needs to allocate a row for every byte range in a large file.
    CGPoint position = scrollView.contentOffset;
    position.y += ((long long)_firstRow - (long long)next) * self.tableView.rowHeight;
    _movingWindow = YES;
    _firstRow = next;
    [self.tableView reloadData];
    [self.tableView layoutIfNeeded];
    scrollView.contentOffset = position;
    _movingWindow = NO;
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section
{
    if (!_version) return _status;
    if (_showText && _loadingText) return WQLocalized(@"Loading…");
    if (_showText && _size && !_textRuns.count) return _readFailed ? _status : WQLocalized(@"No readable UTF-8 in this page");
    return _size ? nil : WQLocalized(@"Empty file");
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath
{
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"hex"]
        ?: [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:@"hex"];
    if (_showText) {
        WQHexTextRun *run = _textRuns[(NSUInteger)indexPath.row];
        NSString *offset = [NSString stringWithFormat:@"0x%llX", run.offset];
        UIListContentConfiguration *text = WQPlistRowContent(run.text, offset, NO, nil);
        text.textProperties.font = WQEditorFont(UIFontWeightRegular, YES, NO);
        NSAttributedString *highlight = [self highlightedTextRun:run];
        if (highlight) text.attributedText = highlight;
        cell.contentConfiguration = text;
        cell.backgroundConfiguration = [UIBackgroundConfiguration listCellConfiguration];
        cell.accessoryType = UITableViewCellAccessoryNone;
        cell.selectionStyle = _readOnly || _loadingText ? UITableViewCellSelectionStyleNone : UITableViewCellSelectionStyleDefault;
        return cell;
    }
    unsigned long long start = (_firstRow + (unsigned long long)indexPath.row) * WQHexRowSize;
    NSData *original = [self originalBytesAtOffset:start];
    NSData *slice = [self displayBytes:original atOffset:start];
    UIListContentConfiguration *content = [UIListContentConfiguration subtitleCellConfiguration];
    content.text = [NSString stringWithFormat:@"%08llX  %@", start, WQHexASCIIPreview(slice)];
    content.secondaryText = slice ? WQHexRowString(slice) : @"…";
    content.textProperties.font = WQEditorFont(UIFontWeightRegular, YES, NO);
    content.secondaryTextProperties.font = content.textProperties.font;
    content.textProperties.color = UIColor.secondaryLabelColor;
    content.secondaryTextProperties.color = [slice isEqualToData:original] ? UIColor.labelColor : UIColor.systemOrangeColor;
    cell.contentConfiguration = content;
    BOOL match = _matchLength && start < _matchOffset + _matchLength && _matchOffset < start + slice.length;
    UIBackgroundConfiguration *background = [UIBackgroundConfiguration listCellConfiguration];
    if (match) background.backgroundColor = [UIColor.systemYellowColor colorWithAlphaComponent:0.28];
    cell.backgroundConfiguration = background;
    cell.accessoryType = UITableViewCellAccessoryNone;
    cell.selectionStyle = _readOnly || !slice ? UITableViewCellSelectionStyleNone : UITableViewCellSelectionStyleDefault;
    return cell;
}

- (NSAttributedString *)highlightedTextRun:(WQHexTextRun *)run
{
    if (!_matchLength) return nil;
    NSData *bytes = [run.text dataUsingEncoding:NSUTF8StringEncoding];
    unsigned long long first = MAX(run.offset, _matchOffset);
    unsigned long long last = MIN(run.offset + bytes.length, _matchOffset + _matchLength);
    if (first >= last) return nil;
    NSRange left = NSMakeRange(0, (NSUInteger)(first - run.offset));
    NSRange hit = NSMakeRange(left.length, (NSUInteger)(last - first));
    NSString *prefix = [[NSString alloc] initWithData:[bytes subdataWithRange:left] encoding:NSUTF8StringEncoding];
    NSString *match = [[NSString alloc] initWithData:[bytes subdataWithRange:hit] encoding:NSUTF8StringEncoding];
    if (!prefix || !match.length) return nil;
    NSMutableAttributedString *text = [[NSMutableAttributedString alloc] initWithString:run.text];
    [text addAttribute:NSBackgroundColorAttributeName value:WQEditorMatchColor()
                range:NSMakeRange(prefix.length, match.length)];
    return text;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath
{
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (_readOnly || _editState.saving || _readFailed) return;
    BOOL textMode = _showText;
    WQHexTextRun *run = textMode ? _textRuns[(NSUInteger)indexPath.row] : nil;
    if (textMode && _loadingText) return;
    unsigned long long start = run ? run.offset : (_firstRow + (unsigned long long)indexPath.row) * WQHexRowSize;
    NSData *original = run ? run.originalBytes : [self originalBytesAtOffset:start];
    if (!original) return;
    NSString *current = run ? run.text : WQHexRowString([self displayBytes:original atOffset:start]);
    NSString *hint = WQLocalizedFormat(textMode ? @"Enter exactly %lu UTF-8 bytes." : @"Enter exactly %lu hexadecimal bytes.",
        (unsigned long)original.length);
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
        NSString *input = weakAlert.textFields.firstObject.text ?: @"";
        NSData *replacement = textMode ? [input dataUsingEncoding:NSUTF8StringEncoding] : WQParseHexExactly(input, original.length);
        if (replacement.length != original.length) { wqh_alert(self, @"Not changed", WQVerbatim(hint)); return; }
        const uint8_t *old = original.bytes, *next = replacement.bytes;
        for (NSUInteger i = 0; i < original.length; i++) {
            if (old[i] == next[i]) [self->_edits removeObjectForKey:@(start + i)];
            else self->_edits[@(start + i)] = @(next[i]);
        }
        [self->_editState noteChange];
        [self resetSearch];
        if (textMode) [self loadTextAtOffset:start];
        else [self.tableView reconfigureRowsAtIndexPaths:self.tableView.indexPathsForVisibleRows ?: @[]];
        [self updateBar];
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
                // A search started before the save read the old bytes: it is
                // dropped (its "Searching" status with it) rather than shown.
                if (self->_searchCancel) {
                    [self->_searchCancel cancel];
                    self->_searchCancel = nil;
                }
                self->_searchGeneration++;
                self->_status = nil;
                if (self->_editState.revision == savedRevision) [self->_edits removeAllObjects];
                [self resetSearch];
                self->_readGeneration++;
                self->_readFailed = NO;
                [self->_blocks removeAllObjects];
                [self->_pendingBlocks removeAllObjects];
                if (self->_showText) [self loadTextAtOffset:self->_textStart];
                else [self.tableView reconfigureRowsAtIndexPaths:self.tableView.indexPathsForVisibleRows ?: @[]];
                [self updateBar];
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
    if (_showText) [self loadTextAtOffset:_textStart];
    else [self.tableView reconfigureRowsAtIndexPaths:self.tableView.indexPathsForVisibleRows ?: @[]];
    [self updateBar];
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

- (void)revealOffset:(unsigned long long)offset
{
    if (offset >= _size) return;
    if (_showText) { [self loadTextAtOffset:offset]; return; }
    unsigned long long row = offset / WQHexRowSize;
    if (row < _firstRow || row >= _firstRow + WQHexWindowRows) {
        unsigned long long count = self.rowCount;
        unsigned long long start = row - MIN(row, WQHexWindowRows / 2);
        _firstRow = MIN(start, count - MIN(count, WQHexWindowRows));
        [self.tableView reloadData];
    }
    NSIndexPath *path = [NSIndexPath indexPathForRow:(NSInteger)(row - _firstRow) inSection:0];
    [self.tableView scrollToRowAtIndexPath:path atScrollPosition:UITableViewScrollPositionMiddle animated:NO];
}

- (void)promptOffset
{
    UIAlertController *alert = wq_alert_controller(@"Go to Offset", nil, UIAlertControllerStyleAlert);
    [alert addTextFieldWithConfigurationHandler:^(UITextField *field) {
        field.placeholder = @"0x0";
        field.autocorrectionType = UITextAutocorrectionTypeNo;
        field.autocapitalizationType = UITextAutocapitalizationTypeNone;
    }];
    [alert addAction:wq_alert_action(@"Cancel", UIAlertActionStyleCancel, nil)];
    __weak UIAlertController *weakAlert = alert;
    [alert addAction:wq_alert_action(@"Go", UIAlertActionStyleDefault, ^(UIAlertAction *__unused action) {
        unsigned long long offset = 0;
        if (!WQHexParseOffset(weakAlert.textFields.firstObject.text, &offset) || offset >= self->_size) {
            wqh_alert(self, @"Offset out of range", WQVerbatim(WQLocalizedFormat(@"0x0 – 0x%llX", self->_size - 1)));
            return;
        }
        [self revealOffset:offset];
    })];
    [self presentViewController:alert animated:YES completion:nil];
}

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
            if (cancelled || generation != self->_searchGeneration || !wqh_is_visible(self) ||
                !(version == self->_version || [version isEqual:self->_version])) return;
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
            [self revealOffset:found];
        });
    });
}

@end
