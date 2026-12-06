//
//  WQPlistEditor.m
//  WQ Files
//
//  GPL-3.0-or-later.
//

#import "WQPlistEditor.h"
#import "WQFieldsController.h"
#import "WQBase64Document.h"
#import "WQMessagePack.h"
#import "WQProtobuf.h"
#import "WQBinaryInspector.h"
#import "WQEditorFile.h"
#import "WQAccess.h"
#import "WQCore.h"
#import "WQUI.h"
#import "WQPlistEditorSupport.h"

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
    if ([self.payload[@"json"] boolValue]) {
        UIBarButtonItem *fields = [[UIBarButtonItem alloc] initWithImage:[UIImage systemImageNamed:@"list.bullet.indent"]
            style:UIBarButtonItemStylePlain target:self action:@selector(openFields)];
        fields.accessibilityLabel = WQLocalized(@"Plist Editor");
        self.navigationItem.rightBarButtonItems = [self.navigationItem.rightBarButtonItems arrayByAddingObject:fields];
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

- (void)openFields
{
    NSString *source = [self.draft isEqualToString:self.initialText] ? self.payload[@"text"] : self.draft;
    WQJSONDocument *doc = [WQJSONDocument documentWithData:[source dataUsingEncoding:NSUTF8StringEncoding]];
    if (!doc) { wqp_alert(self, @"Not a valid value", @"JSON"); return; }
    __weak typeof(self) weakSelf = self;
    WQFieldsController *fields = [[WQFieldsController alloc] initWithDocument:doc readOnly:self.readOnly apply:^BOOL(NSData *data) {
        WQDecodedPayloadController *owner = weakSelf;
        NSString *text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
        id candidate = owner && text ? WQPEncodePayload(owner.payload, owner.original, owner.initialText, text) : nil;
        if (!candidate) return NO;
        owner.draft = text;
        owner.candidate = candidate;
        owner.mode.selectedSegmentIndex = 0;
        [owner changeMode];
        [owner updateStatus];
        return YES;
    }];
    fields.title = self.title;
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:fields];
    nav.modalInPresentation = YES;
    [self presentViewController:nav animated:YES completion:nil];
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

#pragma mark - Editor

@interface WQPlistEditorViewController () <UISearchBarDelegate>
@property (nonatomic, strong) UISearchBar *plistSearchBar;
@property (nonatomic, copy) NSArray<NSNumber *> *filteredRows;
@property (nonatomic, copy) NSString *searchQuery;
@property (nonatomic, strong) WQPlistDocument *doc;
@property (nonatomic, strong) id container;   // NSMutableDictionary or NSMutableArray
@property (nonatomic, copy) NSArray *keys;    // sorted keys (dictionary) or nil (array)
@property (nonatomic, copy) NSString *status; // loading / error text
@property (nonatomic) BOOL isRoot;
@end

@implementation WQPlistEditorViewController {
    NSArray *_sortedKeyCache;
    BOOL _keysDirty;
    BOOL _scalarRoot;
}

- (instancetype)initWithPath:(NSString *)path readOnly:(BOOL)readOnly
{
    if ((self = [super initWithStyle:UITableViewStyleInsetGrouped])) {
        _doc = [WQPlistDocument new];
        _doc.path = path;
        _doc.readOnly = readOnly;
        _doc.edit = [WQEditState new];
        _isRoot = YES;
        _status = WQLocalized(@"Loading…");
        self.title = path.lastPathComponent;
    }
    return self;
}

- (instancetype)initWithDocument:(WQPlistDocument *)doc container:(id)container title:(NSString *)title
{
    if ((self = [super initWithStyle:UITableViewStyleInsetGrouped])) {
        _doc = doc;
        _container = container;
        self.title = title;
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
    if (self.isRoot) {
        self.navigationItem.backAction = [UIAction actionWithHandler:^(UIAction *__unused a) { [weakSelf leave]; }];
        [self load];
    } else {
        self.navigationItem.backAction = [UIAction actionWithHandler:^(UIAction *__unused a) {
            if ([weakSelf blockWhileSaving]) return;
            [weakSelf.navigationController popViewControllerAnimated:YES];
        }];
    }
    [self updateBar];
}

- (void)viewWillAppear:(BOOL)animated
{
    [super viewWillAppear:animated];
    [self refresh];
}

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
    if ([self.container isKindOfClass:NSDictionary.class]) {
        if (!_sortedKeyCache || _keysDirty) {
            _sortedKeyCache = [[self.container allKeys] sortedArrayUsingSelector:@selector(localizedStandardCompare:)];
            _keysDirty = NO;
        }
        self.keys = _sortedKeyCache;
    } else {
        self.keys = nil;
        _sortedKeyCache = nil;
        _keysDirty = NO;
    }
    [self rebuildSearchRows];
    [self updateBar];
    [self.tableView reloadData];
}

- (void)rebuildSearchRows
{
    NSString *query = self.searchQuery;
    if (!query.length || !self.container) {
        self.filteredRows = nil;
        return;
    }
    NSMutableArray<NSNumber *> *matches = [NSMutableArray array];
    NSUInteger count = [self.container count];
    for (NSUInteger i = 0; i < count; i++) {
        NSString *key = self.isArray ? [NSString stringWithFormat:@"%lu", (unsigned long)i] : self.keys[i];
        if (WQPTextMatches(key, query) || WQPValueMatchesSearch([self valueAt:(NSInteger)i], query))
            [matches addObject:@(i)];
    }
    self.filteredRows = matches;
}

// UI rows are filtered; mutation helpers always receive original model rows.
- (NSInteger)modelRow:(NSInteger)visibleRow
{
    return self.filteredRows ? self.filteredRows[(NSUInteger)visibleRow].integerValue : visibleRow;
}

- (void)searchBar:(UISearchBar *)searchBar textDidChange:(NSString *)searchText
{
    if (self.tableView.editing) [self.tableView setEditing:NO animated:NO];
    self.searchQuery = searchText;
    [self rebuildSearchRows];
    [self updateBar];
    [self.tableView reloadData];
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

- (BOOL)isArray
{
    return [self.container isKindOfClass:NSArray.class];
}

- (void)updateBar
{
    NSMutableArray *items = [NSMutableArray array];
    if (!self.doc.readOnly && self.container) {
        UIBarButtonItem *save = [[UIBarButtonItem alloc] initWithTitle:WQLocalizedNullable(@"Save") style:wq_primary_button_style()
                                                                target:self action:@selector(save)];
        save.enabled = self.doc.edit.dirty && !self.doc.edit.saving;
        [items addObject:save];
        UIBarButtonItem *add = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemAdd
                                                                              target:self action:@selector(add)];
        add.enabled = !self.doc.edit.saving;
        if (!_scalarRoot && !self.doc.keyedArchive) [items addObject:add];
    }
    [items addObject:[[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemSearch
        target:self action:@selector(showSearch)]];
    NSMutableArray *menu = [NSMutableArray array];
    __weak typeof(self) weakSelf = self;
    if (!_scalarRoot && self.isArray && !self.doc.keyedArchive && !self.doc.readOnly && !self.doc.edit.saving && self.container && !self.searchQuery.length) {
        [menu addObject:[UIAction actionWithTitle:WQLocalizedNullable(self.tableView.editing ? @"Done Reordering" : @"Reorder Items")
                                            image:[UIImage systemImageNamed:@"arrow.up.arrow.down"] identifier:nil
                                          handler:^(UIAction *__unused a) {
            [weakSelf.tableView setEditing:!weakSelf.tableView.editing animated:YES];
            [weakSelf updateBar];
        }]];
    }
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
    // Ordinary dirty child navigation keeps the shared edits, but no editor
    // may leave while the shared document is being written.
    return self.doc.edit.saving || (self.isRoot && self.doc.edit.dirty);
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
    NSUInteger rootIndex = [nav.viewControllers indexOfObjectPassingTest:^BOOL(UIViewController *vc, NSUInteger __unused i, BOOL *__unused stop) {
        return [vc isKindOfClass:WQPlistEditorViewController.class] && ((WQPlistEditorViewController *)vc).isRoot &&
               ((WQPlistEditorViewController *)vc).doc == self.doc;
    }];
    void (^go)(void) = ^{
        if (rootIndex != NSNotFound && rootIndex > 0)
            [nav popToViewController:nav.viewControllers[rootIndex - 1] animated:then == nil];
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
    if ([self blockWhileSaving] || self.doc.readOnly || !self.doc.edit.dirty) return;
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
        UINavigationController *navigationController = self.navigationController;
        __weak WQPlistEditorViewController *weakSelf = self;
        [self refresh];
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

                WQPlistEditorViewController *origin = weakSelf;
                UINavigationController *nav = navigationController ?: origin.navigationController;
                WQPlistEditorViewController *visible = nil;
                for (UIViewController *controller in nav.viewControllers) {
                    if (![controller isKindOfClass:WQPlistEditorViewController.class]) continue;
                    WQPlistEditorViewController *editor = (WQPlistEditorViewController *)controller;
                    if (editor.doc != doc) continue;
                    [editor refresh];
                    if (controller == nav.visibleViewController) visible = editor;
                }
                if (!visible && origin.doc == doc) {
                    [origin refresh];
                    if (origin.viewIfLoaded.window) visible = origin;
                }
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
    _keysDirty = YES;
    [self.doc.edit noteChange];
    [self refresh];
}

#pragma mark Table

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section
{
    return self.status ? 0 : (NSInteger)(self.filteredRows ? self.filteredRows.count : [self.container count]);
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section
{
    if (self.status) return self.status;
    if (self.filteredRows) return [NSString stringWithFormat:@"%lu / %lu", (unsigned long)self.filteredRows.count, (unsigned long)[self.container count]];
    if (!self.isRoot) return nil;
    NSString *fmt = WQLocalized(WQPlistFormatName(self.doc.format));
    if (self.doc.readOnly) {
        NSString *reason = WQPlistFormatIsWritable(self.doc.format) ? WQLocalized(@"read only") : WQLocalized(@"read only · writing is not supported");
        return WQLocalizedFormat(@"%@ property list · %@", fmt, reason);
    }
    return WQLocalizedFormat(@"%@ property list. Tap a value to edit it, swipe to delete or rename, + to add.", fmt);
}

- (id)keyAt:(NSInteger)row
{
    return self.isArray ? @(row) : self.keys[(NSUInteger)row];
}

- (id)valueAt:(NSInteger)row
{
    return self.isArray ? self.container[(NSUInteger)row] : self.container[self.keys[(NSUInteger)row]];
}

- (void)setValue:(id)value at:(NSInteger)row
{
    if (self.doc.readOnly || self.doc.edit.saving) return;
    if (_scalarRoot) self.doc.root = value;
    if (self.isArray) self.container[(NSUInteger)row] = value;
    else self.container[self.keys[(NSUInteger)row]] = value;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath
{
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"plist"];
    if (!cell) cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:@"plist"];
    cell.accessoryView = nil;
    cell.accessoryType = UITableViewCellAccessoryNone;
    cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    UIListContentConfiguration *c = [UIListContentConfiguration subtitleCellConfiguration];
    NSInteger row = [self modelRow:indexPath.row];
    id value = [self valueAt:row];
    WQPType t = wqp_type(value);
    c.text = self.isArray ? WQLocalizedFormat(@"Item %ld", (long)row) : [self keyAt:row];
    NSDictionary *payload = WQPDecodedPayload(value);
    c.secondaryText = payload
        ? [NSString stringWithFormat:@"%@ · %@ · %@", wqp_type_name(t), WQPPayloadKind(payload),
                                    WQPBoundedStringPreview(payload[@"text"])]
        : WQLocalizedFormat(@"%@ · %@", wqp_type_name(t), wqp_summary(value));
    BOOL base64Plist = t == WQPTypeString && [value hasPrefix:@"YnBsaXN0"];
    if (base64Plist && !payload) c.secondaryText = @"Base64 · binary plist candidate";
    c.secondaryTextProperties.numberOfLines = 3;
    c.secondaryTextProperties.color = UIColor.secondaryLabelColor;
    if (base64Plist || payload || t == WQPTypeDictionary || t == WQPTypeArray || (t == WQPTypeUID && self.doc.keyedArchive)) {
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    } else if (t == WQPTypeBoolean) {
        UISwitch *sw = [UISwitch new];
        sw.on = [value boolValue];
        sw.enabled = !self.doc.readOnly && !self.doc.edit.saving;
        sw.tag = row;
        [sw addTarget:self action:@selector(boolChanged:) forControlEvents:UIControlEventValueChanged];
        cell.accessoryView = sw;
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
    }
    cell.contentConfiguration = c;
    return cell;
}

- (void)boolChanged:(UISwitch *)sw
{
    if (self.doc.readOnly || self.doc.edit.saving) {
        sw.on = [[self valueAt:sw.tag] boolValue];
        return;
    }
    [self setValue:@(sw.on) at:sw.tag];
    [self changed];
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath
{
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (self.doc.edit.saving) return;
    [self.plistSearchBar resignFirstResponder];
    NSInteger row = [self modelRow:indexPath.row];
    id value = [self valueAt:row];
    WQPType t = wqp_type(value);
    // A raw plist key or an already rendered "Item n": shown as is, never
    // looked up as a localization key.
    NSString *name = WQVerbatim(self.isArray ? WQLocalizedFormat(@"Item %ld", (long)row) : [self keyAt:row]);
    if (t == WQPTypeDictionary || t == WQPTypeArray) {
        WQPlistEditorViewController *child = [[WQPlistEditorViewController alloc] initWithDocument:self.doc container:value title:name];
        if (WQPValueMatchesSearch(value, self.searchQuery)) child.searchQuery = self.searchQuery;
        [self.navigationController pushViewController:child animated:YES];
        return;
    }
    if (t == WQPTypeUID) {
        NSNumber *uid = WQPlistArchiveUIDIndex(value);
        NSArray *objects = self.doc.keyedArchive ? self.doc.root[@"$objects"] : nil;
        if (uid && uid.unsignedLongLongValue < objects.count) {
            id target = objects[uid.unsignedIntegerValue];
            NSString *title = [NSString stringWithFormat:@"$objects[%@]", uid];
            if ([target isKindOfClass:NSDictionary.class] || [target isKindOfClass:NSArray.class]) {
                WQPlistEditorViewController *child = [[WQPlistEditorViewController alloc] initWithDocument:self.doc container:target title:title];
                [self.navigationController pushViewController:child animated:YES];
            } else wqp_alert(self, title, wqp_summary(target));
        } else wqp_alert(self, @"Reference value", @"Unable to resolve this keyed-archive reference safely.");
        return;
    }
    NSDictionary *payload = WQPDecodedPayload(value);
    if (payload && [payload[@"json"] boolValue]) {
        NSString *source = payload[@"text"];
        WQJSONDocument *nested = [WQJSONDocument documentWithData:[source dataUsingEncoding:NSUTF8StringEncoding]];
        if (nested && (source.length >= 256 * 1024 || nested.containsWrappedValues)) {
            __weak typeof(self) weakSelf = self;
            WQFieldsController *fields = [[WQFieldsController alloc] initWithDocument:nested readOnly:self.doc.readOnly apply:^BOOL(NSData *data) {
                WQPlistEditorViewController *owner = weakSelf;
                NSString *text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
                id result = text ? WQPEncodePayload(payload, value, source, text) : nil;
                if (!owner || !result || owner.doc.readOnly || owner.doc.edit.saving || ![[owner valueAt:row] isEqual:value]) return NO;
                [owner setValue:result at:row];
                [owner changed];
                return YES;
            }];
            fields.title = name;
            UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:fields];
            nav.modalInPresentation = YES;
            [self presentViewController:nav animated:YES completion:nil];
            return;
        }
    }
    if (payload) {
        WQDecodedPayloadController *controller = [WQDecodedPayloadController new];
        controller.title = name;
        controller.payload = payload;
        controller.original = value;
        controller.readOnly = self.doc.readOnly;
        __weak typeof(self) weakSelf = self;
        controller.done = ^(id candidate) {
            WQPlistEditorViewController *owner = weakSelf;
            if (!owner || owner.doc.readOnly || owner.doc.edit.saving ||
                ![[owner valueAt:row] isEqual:value]) return;
            [owner setValue:candidate at:row];
            [owner changed];
        };
        UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:controller];
        nav.modalPresentationStyle = UIModalPresentationFullScreen;
        [self presentViewController:nav animated:YES completion:nil];
        return;
    }
    id<WQFieldDocument> binary = nil;
    BOOL stringPayload = NO, inspector = NO;
    if (t == WQPTypeString) {
        binary = [WQBase64Document binaryDocumentWithString:value];
        stringPayload = binary != nil;
    } else if (t == WQPTypeData && [value length] > 3) {
        if (WQBinaryInspectorHeader(value) || WQLevelDBTableFooter(value)) {
            binary = [WQBinaryInspector documentWithData:value];
            inspector = binary != nil;
        }
        if (!binary) {
            WQMessagePack *mp = [WQMessagePack documentWithData:value];
            if (mp.singleContainer) binary = mp;
            else {
                WQProtobuf *pb = [WQProtobuf documentWithData:value];
                if (pb.fields.count >= 2) binary = pb;
            }
        }
    }
    if (binary) {
        __weak typeof(self) weakSelf = self;
        WQFieldsController *fields = [[WQFieldsController alloc] initWithDocument:binary readOnly:self.doc.readOnly || inspector apply:^BOOL(NSData *data) {
            WQPlistEditorViewController *owner = weakSelf;
            id result = stringPayload ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : data;
            if (!owner || !result || owner.doc.readOnly || owner.doc.edit.saving || ![[owner valueAt:row] isEqual:value]) return NO;
            [owner setValue:result at:row]; [owner changed]; return YES;
        }];
        fields.title = name;
        UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:fields];
        nav.modalInPresentation = YES;
        [self presentViewController:nav animated:YES completion:nil];
        return;
    }
    if (t == WQPTypeBoolean || self.doc.readOnly || self.doc.edit.saving) return;
    [self editValueOfType:t current:value title:name done:^(id newValue) {
        [self setValue:newValue at:row];
        [self changed];
    }];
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
    if (self.doc.readOnly || self.doc.edit.saving) return;
    UIAlertController *sheet = wq_alert_controller(@"Add", @"Type of the new value", UIAlertControllerStyleActionSheet);
    for (WQPType t = WQPTypeString; t <= WQPTypeArray; t++) {
        [sheet addAction:wq_alert_action(wqp_type_key(t), UIAlertActionStyleDefault, ^(UIAlertAction *__unused x) {
            [self addValueOfType:t];
        })];
    }
    [sheet addAction:wq_alert_action(@"Cancel", UIAlertActionStyleCancel, nil)];
    sheet.popoverPresentationController.barButtonItem = self.navigationItem.rightBarButtonItems.count > 1
        ? self.navigationItem.rightBarButtonItems[1] : self.navigationItem.rightBarButtonItems.firstObject;
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)addValueOfType:(WQPType)t
{
    if (self.doc.readOnly || self.doc.edit.saving) return;
    void (^insert)(NSString *key) = ^(NSString *key) {
        if (self.doc.readOnly || self.doc.edit.saving) return;
        id value = wqp_default(t);
        void (^put)(id) = ^(id v) {
            if (self.doc.readOnly || self.doc.edit.saving) return;
            if (self.isArray) {
                [self.container addObject:v];
            } else {
                if (!key.length) return;  // dictionary insertion always has a validated key
                NSMutableDictionary *dictionary = self.container;
                dictionary[key] = v;
            }
            [self changed];
        };
        if (t == WQPTypeDictionary || t == WQPTypeArray || t == WQPTypeBoolean) { put(value); return; }
        [self editValueOfType:t current:value title:key ? WQVerbatim(key) : @"New Item" done:put];
    };
    if (self.isArray) { insert(nil); return; }
    [self askKey:nil title:@"Key" done:insert];
}

- (void)askKey:(NSString *)current title:(NSString *)title done:(void (^)(NSString *key))done
{
    if (self.doc.readOnly || self.doc.edit.saving) return;
    UIAlertController *a = wq_alert_controller(title, nil, UIAlertControllerStyleAlert);
    [a addTextFieldWithConfigurationHandler:^(UITextField *f) {
        f.text = current;
        f.placeholder = WQLocalizedNullable(@"Key");
        f.autocapitalizationType = UITextAutocapitalizationTypeNone;
        f.autocorrectionType = UITextAutocorrectionTypeNo;
    }];
    [a addAction:wq_alert_action(@"Cancel", UIAlertActionStyleCancel, nil)];
    [a addAction:wq_alert_action(@"OK", UIAlertActionStyleDefault, ^(UIAlertAction *__unused x) {
        NSString *key = a.textFields.firstObject.text ?: @"";
        if (key.length == 0) return;
        if (![key isEqualToString:current] && self.container[key]) {
            wqp_alert(self, @"Key exists", WQVerbatim(WQLocalizedFormat(@"There is already a key named \"%@\".", key)));
            return;
        }
        done(key);
    })];
    [self presentViewController:a animated:YES completion:nil];
}

- (UISwipeActionsConfiguration *)tableView:(UITableView *)tableView
    trailingSwipeActionsConfigurationForRowAtIndexPath:(NSIndexPath *)indexPath
{
    if (_scalarRoot || self.doc.keyedArchive || self.doc.readOnly || self.doc.edit.saving) return nil;
    NSInteger row = [self modelRow:indexPath.row];
    UIContextualAction *del = [UIContextualAction contextualActionWithStyle:UIContextualActionStyleDestructive title:WQLocalizedNullable(@"Delete")
        handler:^(UIContextualAction *__unused action, UIView *__unused view, void (^completion)(BOOL)) {
        if (self.doc.readOnly || self.doc.edit.saving) { completion(NO); return; }
        if (self.isArray) [self.container removeObjectAtIndex:(NSUInteger)row];
        else [self.container removeObjectForKey:self.keys[(NSUInteger)row]];
        [self changed];
        completion(YES);
    }];
    if (self.isArray) return [UISwipeActionsConfiguration configurationWithActions:@[del]];
    UIContextualAction *rename = [UIContextualAction contextualActionWithStyle:UIContextualActionStyleNormal title:WQLocalizedNullable(@"Rename")
        handler:^(UIContextualAction *__unused action, UIView *__unused view, void (^completion)(BOOL)) {
        if (self.doc.readOnly || self.doc.edit.saving) { completion(NO); return; }
        NSString *old = self.keys[(NSUInteger)row];
        [self askKey:old title:@"Rename Key" done:^(NSString *key) {
            if (self.doc.readOnly || self.doc.edit.saving) return;
            if ([key isEqualToString:old]) return;
            id v = self.container[old];
            [self.container removeObjectForKey:old];
            self.container[key] = v;
            [self changed];
        }];
        completion(YES);
    }];
    return [UISwipeActionsConfiguration configurationWithActions:@[del, rename]];
}

- (BOOL)tableView:(UITableView *)tableView canMoveRowAtIndexPath:(NSIndexPath *)indexPath
{
    return !_scalarRoot && self.isArray && !self.doc.keyedArchive && !self.doc.readOnly && !self.doc.edit.saving && !self.searchQuery.length;
}

- (UITableViewCellEditingStyle)tableView:(UITableView *)tableView editingStyleForRowAtIndexPath:(NSIndexPath *)indexPath
{
    return UITableViewCellEditingStyleNone;
}

- (BOOL)tableView:(UITableView *)tableView shouldIndentWhileEditingRowAtIndexPath:(NSIndexPath *)indexPath
{
    return NO;
}

- (void)tableView:(UITableView *)tableView moveRowAtIndexPath:(NSIndexPath *)from toIndexPath:(NSIndexPath *)to
{
    if (self.doc.keyedArchive || self.doc.readOnly || self.doc.edit.saving || self.searchQuery.length) return;
    id v = self.container[(NSUInteger)from.row];
    [self.container removeObjectAtIndex:(NSUInteger)from.row];
    [self.container insertObject:v atIndex:(NSUInteger)to.row];
    [self.doc.edit noteChange];
    dispatch_async(dispatch_get_main_queue(), ^{ [self refresh]; });
}

@end
