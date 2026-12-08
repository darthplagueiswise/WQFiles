//
//  WQPlistEditor.m
//  WQ Files
//
//  GPL-3.0-or-later.
//

#import "WQPlistEditor.h"
#import "WQFieldDocument.h"
#import "WQRowCursor.h"
#import "WQJSONText.h"
#import "WQEmbeddedPlist.h"
#import "WQBase64Document.h"
#import "WQMessagePack.h"
#import "WQProtobuf.h"
#import "WQBinaryInspector.h"
#import "WQEditorFile.h"
#import "WQAccess.h"
#import "WQCore.h"
#import "WQUI.h"
#import "WQPlistEditorSupport.h"
#import "WQPlistRows.h"

typedef NS_ENUM(NSInteger, WQPType) {
    WQPTypeString, WQPTypeInteger, WQPTypeReal, WQPTypeBoolean, WQPTypeDate, WQPTypeData,
    WQPTypeDictionary, WQPTypeArray, WQPTypeUID, WQPTypeUnknown,
};

static WQPType wqp_type(id v)
{
    if ([v isKindOfClass:NSString.class]) return WQPTypeString;
    if ([v isKindOfClass:NSNumber.class]) {
        if (CFGetTypeID((__bridge CFTypeRef)v) == CFBooleanGetTypeID()) return WQPTypeBoolean;
        return CFNumberIsFloatType((__bridge CFNumberRef)v) ? WQPTypeReal : WQPTypeInteger;
    }
    if ([v isKindOfClass:NSDate.class]) return WQPTypeDate;
    if ([v isKindOfClass:NSData.class]) return WQPTypeData;
    if ([v isKindOfClass:NSDictionary.class]) return WQPTypeDictionary;
    if ([v isKindOfClass:NSArray.class]) return WQPTypeArray;
    if (WQPlistIsKeyedArchiveUID(v)) return WQPTypeUID;
    return WQPTypeUnknown;
}

// The English key for a type. Localize it exactly once: pass the key to a
// key-taking helper (wq_alert_action), or use wqp_type_name for embedding.
// Localizing a translated name again collapses types: in Italian, Polish and
// Portuguese "Date" translates to "Data", the key of the Data type.
static NSString *wqp_type_key(WQPType t)
{
    switch (t) {
        case WQPTypeString: return @"String";
        case WQPTypeInteger: return @"Number";
        case WQPTypeReal: return @"Real";
        case WQPTypeBoolean: return @"Boolean";
        case WQPTypeDate: return @"Date";
        case WQPTypeData: return @"Data";
        case WQPTypeDictionary: return @"Dictionary";
        case WQPTypeArray: return @"Array";
        case WQPTypeUID: return @"Reference";
        case WQPTypeUnknown: return WQVerbatim(@"?");
    }
    return WQVerbatim(@"?");
}

// Localized, final text (marked verbatim so no helper looks it up again).
static NSString *wqp_type_name(WQPType t)
{
    return WQVerbatim(WQLocalized(wqp_type_key(t)));
}

static NSString *wqp_hex(NSData *data, NSUInteger max)
{
    const uint8_t *b = data.bytes;
    NSUInteger n = MIN(data.length, max);
    NSMutableString *s = [NSMutableString stringWithCapacity:n * 3];
    for (NSUInteger i = 0; i < n; i++) [s appendFormat:i ? @" %02x" : @"%02x", b[i]];
    if (data.length > max) [s appendString:@" …"];
    return s;
}

static NSString *wqp_summary(id v)
{
    switch (wqp_type(v)) {
        case WQPTypeString: return [v length] ? WQPBoundedStringPreview(v) : WQLocalized(@"(empty)");
        case WQPTypeInteger: case WQPTypeReal: return [v stringValue];
        case WQPTypeBoolean: return [v boolValue] ? WQLocalized(@"YES") : WQLocalized(@"NO");
        case WQPTypeDate: return WQPDateText(v);
        case WQPTypeData: return WQLocalizedFormat(@"%lu bytes · %@", (unsigned long)[v length], wqp_hex(v, 24));
        case WQPTypeDictionary: return WQLocalizedFormat(@"%lu keys", (unsigned long)[v count]);
        case WQPTypeArray: return WQLocalizedFormat(@"%lu items", (unsigned long)[v count]);
        case WQPTypeUID: return WQLocalized(@"keyed-archive reference");
        case WQPTypeUnknown: return WQPBoundedStringPreview([v description]);
    }
    return @"";
}

static NSString *wqp_scalar_text(id value, WQPType t)
{
    if (t == WQPTypeData) return wqp_hex(value, WQPMaxDataBytes);
    if (t == WQPTypeDate) return WQPDateText(value);
    if ([value isKindOfClass:NSString.class]) return value;
    if ([value isKindOfClass:NSNumber.class]) return [value stringValue];
    return @"";
}

static id wqp_default(WQPType t)
{
    switch (t) {
        case WQPTypeString: return @"";
        case WQPTypeInteger: return @0;
        case WQPTypeReal: return @0.0;
        case WQPTypeBoolean: return @NO;
        // Whole seconds: an XML property list can't store a fraction.
        case WQPTypeDate: return [NSDate dateWithTimeIntervalSinceReferenceDate:floor(NSDate.date.timeIntervalSinceReferenceDate)];
        case WQPTypeData: return [NSData data];
        case WQPTypeDictionary: return [NSMutableDictionary dictionary];
        case WQPTypeArray: return [NSMutableArray array];
        case WQPTypeUID: return @"";
        case WQPTypeUnknown: return @"";
    }
    return @"";
}

static void wqp_alert(UIViewController *host, NSString *title, NSString *message)
{
    UIAlertController *a = wq_alert_controller(title, message, UIAlertControllerStyleAlert);
    [a addAction:wq_alert_action(@"OK", UIAlertActionStyleDefault, nil)];
    [host presentViewController:a animated:YES completion:nil];
}

#pragma mark - Document

@interface WQPlistDocument : NSObject
@property (nonatomic, copy) NSString *path;
@property (nonatomic, strong) id root;
@property (nonatomic) NSPropertyListFormat format;
@property (nonatomic) BOOL readOnly;
@property (nonatomic) BOOL keyedArchive;
@property (nonatomic, strong) WQEditState *edit;
@property (nonatomic, strong) NSDictionary<NSString *, NSNumber *> *version;
@end

@implementation WQPlistDocument
@end


// A dedicated multiline editor keeps the encoded candidate separate from the
// draft, so incomplete JSON never touches the plist and Cancel is lossless.
@interface WQDecodedPayloadController : UIViewController <UITextViewDelegate>
@property (nonatomic, strong) NSDictionary *payload;
@property (nonatomic, strong) id original;
@property (nonatomic, strong) id candidate;
@property (nonatomic, copy) NSString *initialText;
@property (nonatomic, copy) NSString *draft;
@property (nonatomic, copy) void (^done)(id);
@property (nonatomic, strong) UITextView *textView;
@property (nonatomic, strong) UILabel *statusLabel;
@property (nonatomic, strong) UIBarButtonItem *applyButton;
@property (nonatomic, strong) UISegmentedControl *mode;
@property (nonatomic) BOOL readOnly;
@end

@implementation WQDecodedPayloadController

- (void)viewDidLoad
{
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.systemBackgroundColor;
    self.navigationItem.largeTitleDisplayMode = UINavigationItemLargeTitleDisplayModeNever;
    self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc]
        initWithBarButtonSystemItem:UIBarButtonSystemItemCancel target:self action:@selector(close)];
    self.applyButton = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemDone
        target:self action:@selector(apply)];
    if (!self.readOnly) self.navigationItem.rightBarButtonItem = self.applyButton;
    self.initialText = WQPDisplayPayload(self.payload);
    self.draft = self.initialText;
    self.candidate = self.original;
    self.mode = [[UISegmentedControl alloc] initWithItems:@[@"Decoded", @"Raw"]];
    self.mode.selectedSegmentIndex = 0;
    [self.mode addTarget:self action:@selector(changeMode) forControlEvents:UIControlEventValueChanged];
    self.statusLabel = [UILabel new];
    self.statusLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
    self.statusLabel.numberOfLines = 0;
    self.textView = [UITextView new];
    self.textView.font = [UIFont monospacedSystemFontOfSize:14 weight:UIFontWeightRegular];
    self.textView.adjustsFontForContentSizeCategory = YES;
    self.textView.autocorrectionType = UITextAutocorrectionTypeNo;
    self.textView.autocapitalizationType = UITextAutocapitalizationTypeNone;
    self.textView.smartQuotesType = UITextSmartQuotesTypeNo;
    self.textView.smartDashesType = UITextSmartDashesTypeNo;
    self.textView.smartInsertDeleteType = UITextSmartInsertDeleteTypeNo;
    self.textView.delegate = self;
    if (@available(iOS 16.0, *)) {
        self.textView.findInteractionEnabled = YES;
        UIBarButtonItem *find = [[UIBarButtonItem alloc] initWithImage:[UIImage systemImageNamed:@"magnifyingglass"]
            style:UIBarButtonItemStylePlain target:self action:@selector(findText)];
        self.navigationItem.rightBarButtonItems = self.readOnly ? @[find] : @[self.applyButton, find];
    }
    self.textView.editable = !self.readOnly;
    self.textView.text = self.draft;
    self.textView.backgroundColor = UIColor.secondarySystemBackgroundColor;
    self.textView.layer.cornerRadius = 12;
    self.textView.textContainerInset = UIEdgeInsetsMake(12, 10, 12, 10);
    UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:@[self.mode, self.statusLabel, self.textView]];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 10;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:stack];
    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [stack.topAnchor constraintEqualToAnchor:safe.topAnchor constant:12],
        [stack.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:16],
        [stack.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-16],
        [stack.bottomAnchor constraintEqualToAnchor:self.view.keyboardLayoutGuide.topAnchor constant:-12]
    ]];
    [self updateStatus];
}

- (void)findText
{
    if (@available(iOS 16.0, *)) [self.textView.findInteraction presentFindNavigatorShowingReplace:NO];
}

- (void)updateStatus
{
    NSString *kind = WQPPayloadKind(self.payload);
    self.statusLabel.text = self.candidate ? [NSString stringWithFormat:@"%@ · %@", kind,
        self.readOnly ? @"Read only" : @"Valid · original storage type preserved"] :
        [NSString stringWithFormat:@"%@ · Invalid JSON or payload exceeds 2 MiB", kind];
    self.statusLabel.textColor = self.candidate ? UIColor.secondaryLabelColor : UIColor.systemRedColor;
    self.applyButton.enabled = self.candidate != nil && !self.readOnly;
}

- (void)textViewDidChange:(UITextView *)textView
{
    if (self.readOnly || self.mode.selectedSegmentIndex != 0) return;
    self.draft = textView.text ?: @"";
    self.candidate = WQPEncodePayload(self.payload, self.original, self.initialText, self.draft);
    [self updateStatus];
}

- (void)changeMode
{
    [self.textView resignFirstResponder];
    BOOL raw = self.mode.selectedSegmentIndex == 1;
    self.textView.editable = !raw && !self.readOnly;
    if (raw) {
        id value = self.candidate;
        // For NSData show its actual serialized XML <data> representation.
        self.textView.text = !value ? @"Invalid draft — no encoded value" :
            ([value isKindOfClass:NSData.class] ? [value base64EncodedStringWithOptions:0] : value);
    } else {
        self.textView.text = self.draft;
    }
}

- (void)close
{
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)apply
{
    if (self.readOnly || !self.candidate) return;
    if (![self.candidate isEqual:self.original] && self.done) self.done(self.candidate);
    [self close];
}
@end

// A row retains the owning collection and its original key or array index.
// Flattening the display does not change the plist's stored structure.
@interface WQPlistEntry : NSObject <WQEditableField>
@property (nonatomic, strong) id collection, slot;
@property (nonatomic, copy) NSString *title;
@property (nonatomic, readonly) id value;
@property (nonatomic, readonly) NSDictionary *payload;
- (void)writeValue:(id)value;
+ (NSArray *)entriesIn:(id)collection;
@end

@interface WQPlistPayloadField : NSObject <WQEditableField>
@property (nonatomic, strong) id<WQEditableField> field;
@property (nonatomic, copy) BOOL (^commit)(void);
@end

@implementation WQPlistPayloadField {
    NSArray *_children;
    BOOL _resolved;
}
- (NSString *)title { return self.field.title; }
- (NSString *)kind { return self.field.kind; }
- (NSString *)text { return self.field.text; }
- (NSString *)searchContext
{
    return [self.field respondsToSelector:@selector(searchContext)] ? [self.field searchContext] : nil;
}
+ (NSArray *)wrap:(NSArray *)fields commit:(BOOL (^)(void))commit
{
    if (!fields) return nil;
    NSMutableArray *rows = [NSMutableArray arrayWithCapacity:fields.count];
    for (id<WQEditableField> field in fields) {
        WQPlistPayloadField *row = [self new];
        row.field = field;
        row.commit = commit;
        [rows addObject:row];
    }
    return rows;
}
- (NSArray *)children
{
    if (!_resolved) {
        _children = [WQPlistPayloadField wrap:self.field.children commit:self.commit];
        _resolved = YES;
    }
    return _children;
}
- (BOOL)setEditedText:(NSString *)text
{
    if (!self.commit) return NO;
    NSString *previous = self.field.text;
    if (![self.field setEditedText:text]) return NO;
    if (self.commit()) return YES;
    [self.field setEditedText:previous];
    return NO;
}
@end

@implementation WQPlistEntry {
    NSArray *_children;
    NSDictionary *_payload;
    BOOL _resolved;
}

+ (NSArray *)entriesIn:(id)collection
{
    BOOL array = [collection isKindOfClass:NSArray.class];
    NSArray *keys = array ? nil : [[collection allKeys] sortedArrayUsingSelector:@selector(localizedStandardCompare:)];
    NSMutableArray *rows = [NSMutableArray arrayWithCapacity:[collection count]];
    for (NSUInteger i = 0; i < [collection count]; i++) {
        WQPlistEntry *row = [self new];
        row.collection = collection;
        row.slot = array ? @(i) : keys[i];
        row.title = array ? WQLocalizedFormat(@"Item %ld", (long)i) : keys[i];
        [rows addObject:row];
    }
    return rows;
}

- (id)value
{
    if ([self.slot isKindOfClass:NSNumber.class]) {
        NSUInteger i = [self.slot unsignedIntegerValue];
        return i < [self.collection count] ? [self.collection objectAtIndex:i] : nil;
    }
    return [self.collection objectForKey:self.slot];
}
- (void)writeValue:(id)value
{
    if ([self.slot isKindOfClass:NSNumber.class])
        [self.collection replaceObjectAtIndex:[self.slot unsignedIntegerValue] withObject:value];
    else [self.collection setObject:value forKey:self.slot];
}
- (NSString *)kind { return wqp_type_key(wqp_type(self.value)); }
- (NSString *)text
{
    id value = self.value;
    return self.payload[@"text"] ?: ([value isKindOfClass:NSString.class] ? value : wqp_summary(value));
}
- (BOOL)setEditedText:(NSString *__unused)text { return NO; }
- (NSDictionary *)payload { [self children]; return _payload; }

- (NSArray *)children
{
    if (_resolved) return _children;
    _resolved = YES;
    id value = self.value;
    WQPType type = wqp_type(value);
    if (type == WQPTypeDictionary || type == WQPTypeArray)
        return _children = [WQPlistEntry entriesIn:value];
    if (type != WQPTypeString && type != WQPTypeData) return nil;

    _payload = WQPDecodedPayload(value);
    id<WQFieldDocument> document = nil;
    NSString *source = _payload[@"text"];
    if ([_payload[@"json"] boolValue] && WQJSONPrefixMayBeContainer([source dataUsingEncoding:NSUTF8StringEncoding])) {
        document = [WQJSONDocument documentWithData:[source dataUsingEncoding:NSUTF8StringEncoding]];
    } else if (!_payload && type == WQPTypeString) {
        document = [WQBase64Document binaryDocumentWithString:value];
    } else if (!_payload && [value length] > 3) {
        if (WQBinaryInspectorHeader(value) || WQWebKitCachePrefix(value) || WQLevelDBTableFooter(value))
            document = [WQBinaryInspector documentWithData:value];
        if (!document) document = [WQEmbeddedPlist documentWithData:value];
        if (!document) {
            WQMessagePack *mp = [WQMessagePack documentWithData:value];
            if (mp.singleContainer) document = mp;
            else {
                WQProtobuf *pb = [WQProtobuf documentWithData:value];
                if (pb.fields.count >= 2) document = pb;
            }
        }
    }
    if (!document) return nil;
    NSDictionary *payload = _payload;
    NSArray *fields = [document isKindOfClass:WQProtobuf.class] ?
        ((WQProtobuf *)document).configurationFields ?: document.fields : document.fields;
    // Each successful scalar edit is serialized through the original carrier.
    // On failure the owning plist slot is untouched.
    __weak typeof(self) weak = self;
    BOOL (^commit)(void) = ^BOOL {
        WQPlistEntry *entry = weak;
        NSData *bytes = document.encodedData;
        if (!entry || !entry.value || !bytes) return NO;
        id encoded = bytes;
        if (payload || type == WQPTypeString) {
            NSString *text = [[NSString alloc] initWithData:bytes encoding:NSUTF8StringEncoding];
            if (!text) return NO;
            encoded = payload ? WQPEncodePayload(payload, value, source, text) : text;
        }
        if (!encoded) return NO;
        [entry writeValue:encoded];
        return YES;
    };
    if ([document isKindOfClass:WQBinaryInspector.class]) commit = nil;
    return _children = [WQPlistPayloadField wrap:fields commit:commit];
}
@end

#pragma mark - Editor

@interface WQPlistEditorViewController () <UISearchBarDelegate>
@property (nonatomic, strong) UISearchBar *plistSearchBar;
@property (nonatomic, copy) NSString *searchQuery;
@property (nonatomic, strong) WQPlistDocument *doc;
@property (nonatomic, strong) id container;   // NSMutableDictionary or NSMutableArray
@property (nonatomic, copy) NSString *status; // loading / error text
@end

@implementation WQPlistEditorViewController {
    NSMutableArray<id<WQEditableField>> *_rows;
    NSMutableArray<NSNumber *> *_levels;
    NSOperationQueue *_walkQueue;
    WQRowCursor *_cursor;
    NSUInteger _generation;
    BOOL _walking, _more;
    NSNumber *_archiveTarget;
    BOOL _scalarRoot;
}

- (instancetype)initWithPath:(NSString *)path readOnly:(BOOL)readOnly
{
    if ((self = [super initWithStyle:UITableViewStyleInsetGrouped])) {
        _doc = [WQPlistDocument new];
        _doc.path = path;
        _doc.readOnly = readOnly;
        _doc.edit = [WQEditState new];
        _status = WQLocalized(@"Loading…");
        self.title = path.lastPathComponent;
    }
    return self;
}

- (void)viewDidLoad
{
    [super viewDidLoad];
    self.navigationItem.largeTitleDisplayMode = UINavigationItemLargeTitleDisplayModeNever;
    self.plistSearchBar = [[UISearchBar alloc] initWithFrame:CGRectMake(0, 0, self.view.bounds.size.width, 56)];
    self.plistSearchBar.placeholder = WQLocalizedNullable(@"Search");
    self.plistSearchBar.delegate = self;
    self.plistSearchBar.text = self.searchQuery;
    self.plistSearchBar.autocorrectionType = UITextAutocorrectionTypeNo;
    self.plistSearchBar.autocapitalizationType = UITextAutocapitalizationTypeNone;
    self.plistSearchBar.searchBarStyle = UISearchBarStyleMinimal;
    if (self.searchQuery.length) self.tableView.tableHeaderView = self.plistSearchBar;
    self.tableView.keyboardDismissMode = UIScrollViewKeyboardDismissModeOnDrag;
    __weak typeof(self) weakSelf = self;
    _rows = [NSMutableArray array];
    _levels = [NSMutableArray array];
    _walkQueue = [NSOperationQueue new];
    _walkQueue.maxConcurrentOperationCount = 1;
    self.navigationItem.backAction = [UIAction actionWithHandler:^(UIAction *__unused a) { [weakSelf leave]; }];
    [self load];
    [self updateBar];
}

- (void)dealloc { [_walkQueue cancelAllOperations]; }

- (void)load
{
    NSString *path = self.doc.path;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSString *error = nil;
        NSDictionary *__unused before = wq_file_version(path);
        // One byte over the limit: a larger file is refused, not read in
        // part (a valid XML prefix would parse and later overwrite it; DR-39).
        NSData *data = WQEditorReadFile(path, WQPMaxSerializedBytes + 1, &error);
        if (data.length > WQPMaxSerializedBytes) {
            data = nil;
            error = WQLocalizedFormat(@"The property list is too large to edit (maximum %lu MiB).", (unsigned long)(WQPMaxSerializedBytes / (1024 * 1024)));
        }
        NSDictionary *version = wq_file_version(path);
        if (data && (!before || ![before isEqualToDictionary:version])) {
            data = nil;
            error = WQLocalized(@"The file changed while it was being read. Open it again.");
        }
        NSPropertyListFormat format = NSPropertyListBinaryFormat_v1_0;
        NSError *parseError = nil;
        id root = data ? [NSPropertyListSerialization propertyListWithData:data
                                                                  options:NSPropertyListMutableContainersAndLeaves
                                                                   format:&format error:&parseError] : nil;
        dispatch_async(dispatch_get_main_queue(), ^{
            self.doc.version = version;
            if (!root) {
                self.status = data ? WQLocalizedFormat(@"Not a property list: %@", parseError.localizedDescription)
                                   : (wq_permission_hint(path, NO) ?: WQLocalizedFormat(@"Cannot read this file: %@", error));
            } else if (![root isKindOfClass:NSMutableDictionary.class] && ![root isKindOfClass:NSMutableArray.class]) {
                // A plist whose root is a single value: wrap it for display only.
                self.doc.format = format;
                self.doc.root = root;
                self->_scalarRoot = YES;
                if (!WQPlistFormatIsWritable(format) || wq_permission_hint(path, YES)) self.doc.readOnly = YES;
                self.container = [NSMutableArray arrayWithObject:root];
                self.status = nil;
            } else {
                if (wq_permission_hint(path, YES)) self.doc.readOnly = YES;   // readable, but only the owner may write
                if (!WQPlistFormatIsWritable(format)) self.doc.readOnly = YES; // OpenStep/unknown format
                self.doc.root = root;
                self.doc.keyedArchive = [root isKindOfClass:NSDictionary.class] &&
                    [root[@"$archiver"] isEqual:@"NSKeyedArchiver"] &&
                    [root[@"$objects"] isKindOfClass:NSArray.class];
                self.doc.format = format;
                self.container = root;
                self.status = nil;
            }
            [self refresh];
        });
    });
}

- (void)refresh
{
    [_walkQueue cancelAllOperations];
    _generation++;
    _cursor = [WQRowCursor new];
    _cursor.query = self.searchQuery;
    _cursor.pageSize = MAX((NSUInteger)300, _rows.count);
    _cursor.stack = [NSMutableArray array];
    [self loadPage:YES];
}

- (void)loadPage:(BOOL)first
{
    _walking = YES;
    [self updateBar];
    WQRowCursor *cursor = _cursor;
    if (!first) cursor.pageSize = 300;
    NSUInteger generation = _generation;
    id collection = self.container;
    NSBlockOperation *task = [NSBlockOperation new];
    __weak NSBlockOperation *weakTask = task;
    __weak typeof(self) weak = self;
    [task addExecutionBlock:^{
        NSBlockOperation *running = weakTask;
        if (!running || running.cancelled) return;
        if (first) {
            WQWalkFrame *root = [WQWalkFrame new];
            root.items = collection ? [WQPlistEntry entriesIn:collection] : @[];
            [cursor.stack addObject:root];
        }
        NSMutableArray *rows = [NSMutableArray array], *levels = [NSMutableArray array];
        [cursor readPage:rows levels:levels operation:running];
        if (running.cancelled) return;
        BOOL more = cursor.stack.count != 0;
        dispatch_async(dispatch_get_main_queue(), ^{
            WQPlistEditorViewController *owner = weak;
            if (!owner || generation != owner->_generation) return;
            if (first) { owner->_rows = rows; owner->_levels = levels; }
            else { [owner->_rows addObjectsFromArray:rows]; [owner->_levels addObjectsFromArray:levels]; }
            owner->_walking = NO;
            owner->_more = more;
            [owner updateBar];
            [owner.tableView reloadData];
            [owner revealArchiveTarget];
        });
    }];
    [_walkQueue addOperation:task];
}

- (void)searchBar:(UISearchBar *)searchBar textDidChange:(NSString *)searchText
{
    _archiveTarget = nil;
    self.searchQuery = searchText;
    [self refresh];
}

- (void)showSearch
{
    self.tableView.tableHeaderView = self.plistSearchBar;
    [self.tableView setContentOffset:CGPointMake(0, -self.tableView.adjustedContentInset.top) animated:NO];
    [self.plistSearchBar becomeFirstResponder];
}

- (void)searchBarSearchButtonClicked:(UISearchBar *)searchBar
{
    [searchBar resignFirstResponder];
}

- (BOOL)canEdit
{
    return !_walking && !self.doc.readOnly && !self.doc.edit.saving;
}

- (void)updateBar
{
    NSMutableArray *items = [NSMutableArray array];
    if (!self.doc.readOnly && self.container) {
        UIBarButtonItem *save = [[UIBarButtonItem alloc] initWithTitle:WQLocalizedNullable(@"Save") style:wq_primary_button_style()
                                                                target:self action:@selector(save)];
        save.enabled = self.doc.edit.dirty && self.canEdit;
        [items addObject:save];
        UIBarButtonItem *add = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemAdd
                                                                              target:self action:@selector(add)];
        add.enabled = self.canEdit;
        if (!_scalarRoot && !self.doc.keyedArchive) [items addObject:add];
    }
    [items addObject:[[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemSearch
        target:self action:@selector(showSearch)]];
    NSMutableArray *menu = [NSMutableArray array];
    __weak typeof(self) weakSelf = self;
    if (self.openAsText) [menu addObject:[UIAction actionWithTitle:WQLocalizedNullable(@"Open as XML Text") image:[UIImage systemImageNamed:@"doc.plaintext"]
                                                         identifier:nil handler:^(UIAction *__unused a) { [weakSelf leaveThen:weakSelf.openAsText]; }]];
    if (self.openAsHex) [menu addObject:[UIAction actionWithTitle:WQLocalizedNullable(@"Open in Hex Viewer") image:[UIImage systemImageNamed:@"number"]
                                                        identifier:nil handler:^(UIAction *__unused a) { [weakSelf leaveThen:weakSelf.openAsHex]; }]];
    if (menu.count)
        [items addObject:[[UIBarButtonItem alloc] initWithImage:[UIImage systemImageNamed:@"ellipsis.circle"]
                                                           menu:[UIMenu menuWithChildren:menu]]];
    self.navigationItem.rightBarButtonItems = items;
}

#pragma mark Leaving and saving

- (BOOL)wq_needsLeaveConfirmation
{
    return self.doc.edit.saving || self.doc.edit.dirty;
}

- (void)leave
{
    [self leaveThen:nil];
}

- (BOOL)blockWhileSaving
{
    if (!self.doc.edit.saving) return NO;
    wqp_alert(self, @"Save in progress", @"Wait for the current save to finish before leaving or making more changes.");
    return YES;
}

// Asks before throwing away unsaved changes, then pops to the folder and runs `then`.
- (void)leaveThen:(void (^)(void))then
{
    if ([self blockWhileSaving]) return;
    UINavigationController *nav = self.navigationController;
    void (^go)(void) = ^{
        [nav popViewControllerAnimated:then == nil];
        if (then) then();
    };
    [self discardIfConfirmedThen:go];
}

// Runs `proceed` at once without unsaved edits, else after the user agreed
// to throw them away.
- (void)discardIfConfirmedThen:(void (^)(void))proceed
{
    if (!self.doc.edit.dirty) { proceed(); return; }
    UIAlertController *a = wq_alert_controller(@"Discard changes?", @"Your edits to this property list have not been saved.", UIAlertControllerStyleAlert);
    [a addAction:wq_alert_action(@"Keep Editing", UIAlertActionStyleCancel, nil)];
    [a addAction:wq_alert_action(@"Discard", UIAlertActionStyleDestructive, ^(UIAlertAction *__unused x) {
        [self.doc.edit discard];
        proceed();
    })];
    [self presentViewController:a animated:YES completion:nil];
}

// Home button: ask before throwing away unsaved changes.
- (void)confirmLeaveThen:(void (^)(void))proceed
{
    if ([self blockWhileSaving]) return;
    [self discardIfConfirmedThen:proceed];
}

- (void)save
{
    if ([self blockWhileSaving] || !self.canEdit || !self.doc.edit.dirty) return;
    WQPlistDocument *doc = self.doc;
    if (!WQPlistFormatIsWritable(doc.format)) {
        wqp_alert(self, @"Read-only format", @"This property list uses an OpenStep/unknown format that cannot be saved by the editor. Use Open as XML Text and choose a supported format explicitly.");
        return;
    }
    if (!doc.version) {
        wqp_alert(self, @"Cannot save safely", @"The current file version is unavailable. Reopen the file before saving again.");
        return;
    }
    NSString *fmt = WQLocalized(WQPlistFormatName(doc.format));
    UIAlertController *a = wq_alert_controller(@"Save changes?", WQVerbatim(WQLocalizedFormat(@"%@ is overwritten in place (%@ format). The current version is backed up first.", doc.path, fmt)), UIAlertControllerStyleAlert);
    [a addAction:wq_alert_action(@"Cancel", UIAlertActionStyleCancel, nil)];
    [a addAction:wq_alert_action(@"Save", UIAlertActionStyleDestructive, ^(UIAlertAction *__unused x) {
        NSUInteger savedRevision = [doc.edit beginSave];
        NSDictionary *expectedVersion = [doc.version copy];
        NSString *path = [doc.path copy];
        NSPropertyListFormat format = doc.format;
        id root = doc.root;
        __weak WQPlistEditorViewController *weakSelf = self;
        [self updateBar];
        [self.tableView reloadData];
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            NSError *serializationError = nil;
            NSString *writeError = nil;
            BOOL ok = NO;
            NSDictionary *savedVersion = nil;
            NSString *copyError = nil;
            id snapshot = WQPlistImmutableCopy(root, &copyError);
            NSData *data = snapshot ? [NSPropertyListSerialization dataWithPropertyList:snapshot
                                                                                     format:format
                                                                                    options:0
                                                                                      error:&serializationError] : nil;
            if (!snapshot) {
                writeError = copyError ?: WQLocalized(@"The edited property list contains an unsupported value.");
            } else if (format == NSPropertyListXMLFormat_v1_0 && WQPHasFractionalDate(snapshot)) {
                writeError = WQLocalized(@"This XML property list can only store dates to the second, and a date here has a fraction of a second. Remove the fraction from the date, then save again. Nothing was saved.");
            } else if (!data) {
                writeError = serializationError.localizedDescription ?: WQLocalized(@"The edited property list is not valid.");
            } else if (!WQPSerializedDataWithinLimit(data)) {
                writeError = WQLocalizedFormat(@"The serialized property list is too large (maximum %lu MiB).", (unsigned long)(WQPMaxSerializedBytes / (1024 * 1024)));
            } else {
                NSError *validationError = nil;
                id check = [NSPropertyListSerialization propertyListWithData:data
                                                                        options:NSPropertyListImmutable
                                                                         format:NULL
                                                                          error:&validationError];
                if (!check) {
                    writeError = validationError.localizedDescription ?: WQLocalized(@"The serialized property list could not be validated.");
                } else {
                    int writable = open(path.fileSystemRepresentation, O_WRONLY | O_NOFOLLOW | O_NONBLOCK);
                    ok = writable >= 0 && wq_write_if_unchanged_get_version(path, data, expectedVersion, &savedVersion, &writeError);
                    if (writable >= 0) close(writable);
                    else writeError = [NSString stringWithUTF8String:strerror(errno)];
                }
            }
            dispatch_async(dispatch_get_main_queue(), ^{
                [doc.edit finishSave:ok revision:savedRevision];
                // Returned while the saved bytes were verified on the locked
                // descriptor; a later external change is rejected next save.
                if (ok) doc.version = savedVersion;

                WQPlistEditorViewController *visible = weakSelf;
                [visible updateBar];
                [visible.tableView reloadData];
                if (!ok && visible.viewIfLoaded.window) {
                    NSString *hint = wq_permission_hint(path, YES);
                    NSString *reason = hint ?: writeError;
                    wqp_alert(visible, @"Save failed", reason ? WQVerbatim(reason) : @"Unknown error");
                }
            });
        });
    })];
    [self presentViewController:a animated:YES completion:nil];
}

- (void)changed
{
    if (self.doc.readOnly || self.doc.edit.saving) return;
    // Callers have already changed the data. Record it even during a save: the
    // newer revision keeps the document dirty when that save finishes. The
    // guard above also protects stale UI callbacks from changing readonly or
    // frozen documents.
    if (_scalarRoot) self.doc.root = [self.container firstObject];
    [self.doc.edit noteChange];
    [self refresh];
}

#pragma mark Table

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section
{
    return self.status ? 0 : (NSInteger)_rows.count + (_more ? 1 : 0);
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section
{
    if (self.status) return self.status;
    if (self.searchQuery.length && !_walking && !_rows.count) return WQLocalized(@"Not found");
    NSString *fmt = WQLocalized(WQPlistFormatName(self.doc.format));
    if (self.doc.readOnly) {
        NSString *reason = WQPlistFormatIsWritable(self.doc.format) ? WQLocalized(@"read only") : WQLocalized(@"read only · writing is not supported");
        return WQLocalizedFormat(@"%@ property list · %@", fmt, reason);
    }
    return WQLocalizedFormat(@"%@ property list. Tap a value to edit it, swipe to delete or rename, + to add.", fmt);
}

- (void)revealArchiveTarget
{
    if (!_archiveTarget || _walking) return;
    NSArray *objects = self.doc.root[@"$objects"];
    NSUInteger i = [_rows indexOfObjectPassingTest:^BOOL(id<WQEditableField> row, NSUInteger __unused index, BOOL *__unused stop) {
        if (![row isKindOfClass:WQPlistEntry.class]) return NO;
        WQPlistEntry *entry = (WQPlistEntry *)row;
        return entry.collection == objects && [entry.slot isEqual:self->_archiveTarget];
    }];
    if (i != NSNotFound) {
        _archiveTarget = nil;
        [self.tableView scrollToRowAtIndexPath:[NSIndexPath indexPathForRow:(NSInteger)i inSection:0]
                         atScrollPosition:UITableViewScrollPositionMiddle animated:YES];
    } else if (_more) [self loadPage:NO];
    else _archiveTarget = nil;
}

- (void)writeValue:(id)value toEntry:(WQPlistEntry *)entry
{
    if (!self.canEdit) return;
    [entry writeValue:value];
    [self changed];
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath
{
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"plist"];
    if (!cell) cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:@"plist"];
    cell.accessoryView = nil;
    cell.accessoryType = UITableViewCellAccessoryNone;
    cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    cell.indentationWidth = 12;
    NSUInteger index = (NSUInteger)indexPath.row;
    if (index >= _rows.count) {
        cell.indentationLevel = 0;
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        cell.contentConfiguration = WQPlistRowContent(WQLocalized(@"Loading…"), nil);
        return cell;
    }

    id<WQEditableField> row = _rows[index];
    WQPlistEntry *entry = [row isKindOfClass:WQPlistEntry.class] ? (WQPlistEntry *)row : nil;
    id value = entry.value;
    WQPType type = entry ? wqp_type(value) : WQPTypeUnknown;
    BOOL nativeGroup = type == WQPTypeDictionary || type == WQPTypeArray;
    BOOL group = nativeGroup || row.children != nil;
    BOOL boolean = !group && ([row.kind isEqual:@"Boolean"] || [row.kind isEqual:@"bool"]);
    NSString *text = group ? (nativeGroup ? wqp_summary(value) :
        WQLocalizedFormat(@"%lu items", (unsigned long)row.children.count)) : row.text;
    if (boolean) {
        BOOL on = entry ? [value boolValue] : [text isEqual:@"true"];
        text = WQLocalized(on ? @"YES" : @"NO");
        BOOL editable = self.canEdit && (entry || [(WQPlistPayloadField *)row commit] != nil);
        UISwitch *toggle = WQPlistRowToggle(row.title, on, editable);
        __weak typeof(self) weak = self;
        [toggle addAction:[UIAction actionWithHandler:^(UIAction *action) {
            WQPlistEditorViewController *owner = weak;
            UISwitch *control = (UISwitch *)action.sender;
            if (!owner.canEdit) { control.on = on; return; }
            if (entry) [owner writeValue:@(control.on) toEntry:entry];
            else if ([row setEditedText:control.on ? @"true" : @"false"]) [owner changed];
            else control.on = on;
        }] forControlEvents:UIControlEventValueChanged];
        cell.accessoryView = toggle;
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
    } else if (group) {
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        if (nativeGroup && !self.doc.readOnly && !self.doc.keyedArchive) {
            UIButton *add = [UIButton buttonWithType:UIButtonTypeSystem];
            [add setImage:[UIImage systemImageNamed:@"plus.circle"] forState:UIControlStateNormal];
            add.accessibilityLabel = WQLocalized(@"Add");
            add.accessibilityValue = row.title;
            add.frame = CGRectMake(0, 0, 44, 44);
            __weak typeof(self) weak = self;
            [add addAction:[UIAction actionWithHandler:^(UIAction *action) {
                [weak addToCollection:value anchor:action.sender];
            }] forControlEvents:UIControlEventTouchUpInside];
            cell.accessoryView = add;
        }
    }
    NSString *kind = entry ? wqp_type_name(type) : WQLocalized(row.kind);
    if (entry.payload) kind = [NSString stringWithFormat:@"%@ · %@", kind, WQPPayloadKind(entry.payload)];
    NSString *summary = WQLocalizedFormat(@"%@ · %@", kind, WQPBoundedStringPreview(text ?: @""));
    cell.contentConfiguration = WQPlistRowContent(row.title, summary);
    cell.indentationLevel = MIN(6, _levels[index].integerValue);
    return cell;
}

- (void)tableView:(UITableView *)tableView willDisplayCell:(UITableViewCell *)cell forRowAtIndexPath:(NSIndexPath *)path
{
    if (_more && !_walking && !self.doc.edit.saving && (NSUInteger)path.row >= _rows.count)
        [self loadPage:NO];
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath
{
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (_walking || self.doc.edit.saving || (NSUInteger)indexPath.row >= _rows.count) return;
    id<WQEditableField> row = _rows[(NSUInteger)indexPath.row];
    if (row.children) return;
    [self.plistSearchBar resignFirstResponder];
    if (![row isKindOfClass:WQPlistEntry.class]) {
        [self editPayloadField:(WQPlistPayloadField *)row];
        return;
    }
    WQPlistEntry *entry = (WQPlistEntry *)row;
    id value = entry.value;
    WQPType type = wqp_type(value);
    if (type == WQPTypeUID) {
        NSNumber *uid = WQPlistArchiveUIDIndex(value);
        NSArray *objects = self.doc.keyedArchive ? self.doc.root[@"$objects"] : nil;
        if (uid && uid.unsignedLongLongValue < objects.count) {
            _archiveTarget = uid;
            if (self.searchQuery.length) {
                self.searchQuery = @"";
                self.plistSearchBar.text = @"";
                [self refresh];
            } else [self revealArchiveTarget];
        } else wqp_alert(self, @"Reference value", @"Unable to resolve this keyed-archive reference safely.");
        return;
    }
    if (entry.payload) { [self editDecodedEntry:entry]; return; }
    if (type == WQPTypeBoolean || !self.canEdit) return;
    [self editValueOfType:type current:value title:WQVerbatim(row.title) done:^(id newValue) {
        [self writeValue:newValue toEntry:entry];
    }];
}

- (void)editDecodedEntry:(WQPlistEntry *)entry
{
    WQDecodedPayloadController *controller = [WQDecodedPayloadController new];
    controller.title = entry.title;
    controller.payload = entry.payload;
    controller.original = entry.value;
    controller.readOnly = self.doc.readOnly;
    __weak typeof(self) weak = self;
    controller.done = ^(id candidate) { [weak writeValue:candidate toEntry:entry]; };
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:controller];
    nav.modalPresentationStyle = UIModalPresentationFullScreen;
    [self presentViewController:nav animated:YES completion:nil];
}

- (void)editPayloadField:(WQPlistPayloadField *)row
{
    NSString *current = row.text ?: @"";
    // A sheet edits a scalar from the expanded row. Containers never present it.
    UIAlertController *alert = wq_alert_controller(WQVerbatim(row.title), WQVerbatim(current), UIAlertControllerStyleAlert);
    if (self.canEdit && row.commit && ![row.kind isEqual:@"UID"]) {
        [alert addTextFieldWithConfigurationHandler:^(UITextField *field) {
            field.text = current;
            field.autocorrectionType = UITextAutocorrectionTypeNo;
            field.autocapitalizationType = UITextAutocapitalizationTypeNone;
        }];
        [alert addAction:wq_alert_action(@"Cancel", UIAlertActionStyleCancel, nil)];
        __weak UIAlertController *weakAlert = alert;
        [alert addAction:wq_alert_action(@"Set", UIAlertActionStyleDefault, ^(UIAlertAction *__unused action) {
            if (!self.canEdit) return;
            NSString *text = weakAlert.textFields.firstObject.text ?: @"";
            if ([text isEqual:current]) return;
            if ([row setEditedText:text]) [self changed];
            else wqp_alert(self, @"Not a valid value", WQVerbatim(row.kind));
        })];
    } else [alert addAction:wq_alert_action(@"OK", UIAlertActionStyleDefault, nil)];
    [self presentViewController:alert animated:YES completion:nil];
}

// Asks for a scalar value of type `t`; `done` gets the parsed value.
- (void)editValueOfType:(WQPType)t current:(id)current title:(NSString *)title done:(void (^)(id value))done
{
    if (self.doc.readOnly || self.doc.edit.saving) return;
    if (t == WQPTypeUID) return;
    if (t == WQPTypeData && [current length] > WQPMaxDataBytes) {
        wqp_alert(self, @"Too large to edit here", @"Data over 4 KB can't be edited in this editor.");
        return;
    }
    if (t == WQPTypeString && [current length] > WQPMaxStringInputCharacters) {
        wqp_alert(self, @"Too large to edit here", @"Strings over 64 KB can't be edited in this editor.");
        return;
    }
    NSString *hint = nil;
    switch (t) {
        case WQPTypeInteger: hint = WQLocalized(@"Whole number"); break;
        case WQPTypeReal: hint = WQLocalized(@"Number"); break;
        case WQPTypeDate: hint = WQLocalized(@"ISO 8601, e.g. 2026-11-09T15:00:00Z"); break;
        case WQPTypeData: hint = WQLocalized(@"Hex bytes, e.g. 01 ab ff"); break;
        default: break;
    }
    UIAlertController *a = wq_alert_controller(title, WQVerbatim([wqp_type_name(t) stringByAppendingString:hint ? [@" · " stringByAppendingString:hint] : @""]), UIAlertControllerStyleAlert);
    NSString *initialText = wqp_scalar_text(current, t);
    [a addTextFieldWithConfigurationHandler:^(UITextField *f) {
        f.text = initialText;
        f.autocapitalizationType = UITextAutocapitalizationTypeNone;
        f.autocorrectionType = UITextAutocorrectionTypeNo;
        f.clearButtonMode = UITextFieldViewModeAlways;
        if (t == WQPTypeInteger) f.keyboardType = UIKeyboardTypeNumbersAndPunctuation;
        // Not the decimal pad: it has no minus and no "e".
        if (t == WQPTypeReal) f.keyboardType = UIKeyboardTypeNumbersAndPunctuation;
    }];
    [a addAction:wq_alert_action(@"Cancel", UIAlertActionStyleCancel, nil)];
    __weak UIAlertController *weakAlert = a;   // the action belongs to the alert
    [a addAction:wq_alert_action(@"Set", UIAlertActionStyleDefault, ^(UIAlertAction *__unused x) {
        NSString *text = weakAlert.textFields.firstObject.text ?: @"";
        id value = nil;
        if (t != WQPTypeData && !WQPStringInputWithinLimit(text)) {
            wqp_alert(self, @"Value too large", @"Scalar values are limited to 64 KB in this editor.");
            return;
        }
        if (t == WQPTypeData && !WQPDataInputWithinLimit(text)) {
            wqp_alert(self, @"Value too large", @"Hex input is limited to 16 KB in this editor.");
            return;
        }
        // Unchanged text keeps the original value exactly (sub-millisecond
        // date precision, integer representation, data bytes).
        if (current && [text isEqualToString:initialText]) { done(current); return; }
        switch (t) {
            case WQPTypeString: value = text; break;
            case WQPTypeInteger: value = WQPParseInteger(text); break;   // rejects overflow, keeps unsigned 64-bit
            case WQPTypeReal: value = WQPParseReal(text); break;   // accepts "1,5"; rejects 1e999
            case WQPTypeDate: value = WQPParseDate(text); break;
            case WQPTypeData: {
                NSData *data = WQParseHex(text, YES);
                if (data.length > WQPMaxDataBytes) {
                    wqp_alert(self, @"Value too large", @"Data values are limited to 4 KB in this editor.");
                    return;
                }
                value = data;
                break;
            }
            default: break;
        }
        if (!value) { wqp_alert(self, @"Not a valid value", WQVerbatim(WQLocalizedFormat(@"Expected: %@", hint ?: wqp_type_name(t)))); return; }
        done(value);
    })];
    [self presentViewController:a animated:YES completion:nil];
}

#pragma mark Adding, deleting, renaming, moving

- (void)add
{
    [self addToCollection:self.container anchor:self.navigationItem.rightBarButtonItems.count > 1
        ? self.navigationItem.rightBarButtonItems[1] : self.navigationItem.rightBarButtonItems.firstObject];
}

- (void)addToCollection:(id)collection anchor:(id)anchor
{
    if (!self.canEdit || !collection || self.doc.keyedArchive || _scalarRoot) return;
    UIAlertController *sheet = wq_alert_controller(@"Add", @"Type of the new value", UIAlertControllerStyleActionSheet);
    for (WQPType t = WQPTypeString; t <= WQPTypeArray; t++) {
        [sheet addAction:wq_alert_action(wqp_type_key(t), UIAlertActionStyleDefault, ^(UIAlertAction *__unused x) {
            [self addValueOfType:t toCollection:collection];
        })];
    }
    [sheet addAction:wq_alert_action(@"Cancel", UIAlertActionStyleCancel, nil)];
    if ([anchor isKindOfClass:UIView.class]) {
        UIView *source = anchor;
        sheet.popoverPresentationController.sourceView = source;
        sheet.popoverPresentationController.sourceRect = source.bounds;
    } else sheet.popoverPresentationController.barButtonItem = anchor;
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)addValueOfType:(WQPType)t toCollection:(id)collection
{
    if (!self.canEdit) return;
    BOOL array = [collection isKindOfClass:NSArray.class];
    void (^insert)(NSString *) = ^(NSString *key) {
        id value = wqp_default(t);
        void (^put)(id) = ^(id v) {
            if (!self.canEdit) return;
            if (array) [collection addObject:v];
            else [collection setObject:v forKey:key];
            [self changed];
        };
        if (t == WQPTypeDictionary || t == WQPTypeArray || t == WQPTypeBoolean) { put(value); return; }
        [self editValueOfType:t current:value title:key ? WQVerbatim(key) : @"New Item" done:put];
    };
    if (array) insert(nil);
    else [self askKey:nil inDictionary:collection title:@"Key" done:insert];
}

- (void)askKey:(NSString *)current inDictionary:(NSDictionary *)dictionary title:(NSString *)title
          done:(void (^)(NSString *key))done
{
    if (!self.canEdit) return;
    UIAlertController *a = wq_alert_controller(title, nil, UIAlertControllerStyleAlert);
    [a addTextFieldWithConfigurationHandler:^(UITextField *f) {
        f.text = current;
        f.placeholder = WQLocalizedNullable(@"Key");
        f.autocapitalizationType = UITextAutocapitalizationTypeNone;
        f.autocorrectionType = UITextAutocorrectionTypeNo;
    }];
    [a addAction:wq_alert_action(@"Cancel", UIAlertActionStyleCancel, nil)];
    __weak UIAlertController *weakAlert = a;
    [a addAction:wq_alert_action(@"OK", UIAlertActionStyleDefault, ^(UIAlertAction *__unused x) {
        NSString *key = weakAlert.textFields.firstObject.text;
        if (!key.length || !self.canEdit) return;
        if (![key isEqualToString:current] && dictionary[key]) {
            wqp_alert(self, @"Key exists", WQVerbatim(WQLocalizedFormat(@"There is already a key named \"%@\".", key)));
            return;
        }
        done(key);
    })];
    [self presentViewController:a animated:YES completion:nil];
}

- (void)moveEntry:(WQPlistEntry *)entry
{
    NSMutableArray *array = entry.collection;
    NSUInteger from = [entry.slot unsignedIntegerValue];
    UIAlertController *alert = wq_alert_controller(@"Reorder Items",
        WQVerbatim(WQLocalizedFormat(@"Item %ld", (long)array.count - 1)), UIAlertControllerStyleAlert);
    [alert addTextFieldWithConfigurationHandler:^(UITextField *field) {
        field.text = [entry.slot stringValue];
        field.keyboardType = UIKeyboardTypeNumberPad;
    }];
    [alert addAction:wq_alert_action(@"Cancel", UIAlertActionStyleCancel, nil)];
    __weak UIAlertController *weakAlert = alert;
    [alert addAction:wq_alert_action(@"Move", UIAlertActionStyleDefault, ^(UIAlertAction *__unused action) {
        if (!self.canEdit || from >= array.count) return;
        NSNumber *number = WQPParseInteger(weakAlert.textFields.firstObject.text ?: @"");
        NSUInteger to = number.unsignedIntegerValue;
        if (!number || number.longLongValue < 0 || to >= array.count) {
            wqp_alert(self, @"Not a valid value", WQVerbatim(WQLocalizedFormat(@"Item %ld", (long)array.count - 1)));
            return;
        }
        if (from == to) return;
        id value = array[from];
        [array removeObjectAtIndex:from];
        [array insertObject:value atIndex:to];
        [self changed];
    })];
    [self presentViewController:alert animated:YES completion:nil];
}

- (UISwipeActionsConfiguration *)tableView:(UITableView *)tableView
    trailingSwipeActionsConfigurationForRowAtIndexPath:(NSIndexPath *)indexPath
{
    NSUInteger i = (NSUInteger)indexPath.row;
    if (!self.canEdit || _scalarRoot || self.doc.keyedArchive || i >= _rows.count ||
        ![_rows[i] isKindOfClass:WQPlistEntry.class]) return nil;
    WQPlistEntry *entry = (WQPlistEntry *)_rows[i];
    BOOL array = [entry.collection isKindOfClass:NSArray.class];
    id original = entry.value;
    UIContextualAction *del = [UIContextualAction contextualActionWithStyle:UIContextualActionStyleDestructive title:WQLocalizedNullable(@"Delete")
        handler:^(UIContextualAction *__unused action, UIView *__unused view, void (^completion)(BOOL)) {
        if (!self.canEdit || entry.value != original) { completion(NO); return; }
        if (array) [entry.collection removeObjectAtIndex:[entry.slot unsignedIntegerValue]];
        else [entry.collection removeObjectForKey:entry.slot];
        completion(YES);
        [self changed];
    }];
    UIContextualAction *other = [UIContextualAction contextualActionWithStyle:UIContextualActionStyleNormal
        title:WQLocalizedNullable(array ? @"Move" : @"Rename")
        handler:^(UIContextualAction *__unused action, UIView *__unused view, void (^completion)(BOOL)) {
        if (!self.canEdit || entry.value != original) { completion(NO); return; }
        completion(YES);
        if (array) {
            [self moveEntry:entry];
        } else {
            [self askKey:entry.slot inDictionary:entry.collection title:@"Rename Key" done:^(NSString *key) {
                if ([key isEqualToString:entry.slot] || entry.value != original) return;
                [entry.collection removeObjectForKey:entry.slot];
                [entry.collection setObject:original forKey:key];
                [self changed];
            }];
        }
    }];
    return [UISwipeActionsConfiguration configurationWithActions:@[del, other]];
}

- (UIContextMenuConfiguration *)tableView:(UITableView *)tableView
    contextMenuConfigurationForRowsAtIndexPaths:(NSArray<NSIndexPath *> *)paths point:(CGPoint)point
{
    NSUInteger i = (NSUInteger)paths.firstObject.row;
    if (_walking || paths.count != 1 || i >= _rows.count || ![_rows[i] isKindOfClass:WQPlistEntry.class]) return nil;
    WQPlistEntry *entry = (WQPlistEntry *)_rows[i];
    if (!entry.payload || !entry.children) return nil;
    __weak typeof(self) weak = self;
    return [UIContextMenuConfiguration configurationWithIdentifier:nil previewProvider:nil
        actionProvider:^UIMenu *(NSArray<UIMenuElement *> *__unused suggested) {
        UIAction *source = [UIAction actionWithTitle:WQLocalized(@"Open as Text")
            image:[UIImage systemImageNamed:@"doc.plaintext"] identifier:nil handler:^(UIAction *__unused action) {
            if (!weak.doc.edit.saving) [weak editDecodedEntry:entry];
        }];
        return [UIMenu menuWithChildren:@[source]];
    }];
}

@end
