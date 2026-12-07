#import "WQFieldsController.h"
#import "WQEditorFile.h"
#import "WQProtobuf.h"
#import "WQMessagePack.h"
#import "WQBase64Document.h"
#import "WQBinaryInspector.h"
#import "WQTextPages.h"
#import "WQRowCursor.h"
#import "WQPlistEditorSupport.h"
#import "WQPlistRows.h"
#import "WQAccess.h"
#import "WQUI.h"
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <fcntl.h>
#import <unistd.h>

@interface WQFieldValueController : UIViewController
@property (nonatomic, strong) id<WQEditableField> field;
@property (nonatomic, copy) void (^applied)(void);
@property (nonatomic, strong) UITextView *editor;
@property (nonatomic) BOOL readOnly;
@property (nonatomic, strong) NSMutableArray<NSString *> *pages;
@property (nonatomic) NSUInteger page;
- (void)showPage;
- (void)movePage:(UIBarButtonItem *)sender;
@end

@implementation WQFieldValueController
- (void)viewDidLoad
{
    [super viewDidLoad];
    self.title = self.field.title;
    self.navigationItem.prompt = self.field.kind;
    self.view.backgroundColor = UIColor.systemBackgroundColor;
    self.editor = [UITextView new];
    if (!self.pages) self.pages = WQTextPages(self.field.text ?: @"", 8192);
    self.editor.text = self.pages.firstObject;
    self.editor.font = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
    self.editor.adjustsFontForContentSizeCategory = YES;
    self.editor.autocorrectionType = UITextAutocorrectionTypeNo;
    self.editor.autocapitalizationType = UITextAutocapitalizationTypeNone;
    self.editor.smartQuotesType = UITextSmartQuotesTypeNo;
    self.editor.smartDashesType = UITextSmartDashesTypeNo;
    self.editor.smartInsertDeleteType = UITextSmartInsertDeleteTypeNo;
    self.editor.editable = !self.readOnly;
    self.editor.findInteractionEnabled = YES;
    self.editor.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:self.editor];
    UILayoutGuide *guide = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [self.editor.topAnchor constraintEqualToAnchor:guide.topAnchor],
        [self.editor.bottomAnchor constraintEqualToAnchor:self.view.keyboardLayoutGuide.topAnchor],
        [self.editor.leadingAnchor constraintEqualToAnchor:guide.leadingAnchor constant:12],
        [self.editor.trailingAnchor constraintEqualToAnchor:guide.trailingAnchor constant:-12]
    ]];
    UIBarButtonItem *find = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemSearch target:self action:@selector(find)];
    UIBarButtonItem *done = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemDone target:self action:@selector(apply)];
    self.navigationItem.rightBarButtonItems = self.readOnly ? @[find] : @[done, find];
    self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemCancel target:self action:@selector(close)];
    if (self.pages.count > 1) {
        UIBarButtonItem *prev = [[UIBarButtonItem alloc] initWithImage:[UIImage systemImageNamed:@"chevron.left"] style:UIBarButtonItemStylePlain target:self action:@selector(movePage:)];
        prev.tag = -1;
        UIBarButtonItem *next = [[UIBarButtonItem alloc] initWithImage:[UIImage systemImageNamed:@"chevron.right"] style:UIBarButtonItemStylePlain target:self action:@selector(movePage:)];
        next.tag = 1;
        self.toolbarItems = @[prev, [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemFlexibleSpace target:nil action:nil], next];
        // Page navigation in the navigation bar avoids keyboard/toolbar layout conflicts.
        self.navigationItem.rightBarButtonItems = [self.navigationItem.rightBarButtonItems arrayByAddingObjectsFromArray:@[next, prev]];
        [self showPage];
    }
}
- (void)showPage
{
    self.editor.text = self.pages[self.page];
    self.navigationItem.prompt = [NSString stringWithFormat:@"%@ · %lu/%lu · Find in page", self.field.kind, (unsigned long)self.page+1, (unsigned long)self.pages.count];
}
- (void)movePage:(UIBarButtonItem *)sender
{
    NSInteger next = (NSInteger)self.page + sender.tag;
    if (next < 0 || (NSUInteger)next >= self.pages.count) return;
    self.pages[self.page] = self.editor.text ?: @"";
    self.page = (NSUInteger)next;
    [self showPage];
}
- (void)find { [self.editor.findInteraction presentFindNavigatorShowingReplace:NO]; }
- (void)close { [self dismissViewControllerAnimated:YES completion:nil]; }
- (void)apply
{
    self.pages[self.page] = self.editor.text ?: @"";
    NSString *value = [self.pages componentsJoinedByString:@""];
    if (![value isEqualToString:self.field.text]) {
        if (![self.field setEditedText:value]) {
            UIAlertController *a = wq_alert_controller(@"Not a valid value", WQVerbatim(self.field.kind), UIAlertControllerStyleAlert);
            [a addAction:wq_alert_action(@"OK", UIAlertActionStyleDefault, nil)];
            [self presentViewController:a animated:YES completion:nil];
            return;
        }
        self.applied();
    }
    [self close];
}
@end

@interface WQFieldsController () <UIDocumentPickerDelegate>
@end

@implementation WQFieldsController {
    id<WQFieldDocument> _document;
    NSString *_path;
    WQStructuredFormat _format;
    BOOL _readOnly, _dirty, _saving;
    NSDictionary *_version;
    BOOL (^_apply)(NSData *);
    UISearchBar *_search;
    NSMutableSet *_expanded;
    NSMutableArray<id<WQEditableField>> *_rows;
    NSMutableArray<NSNumber *> *_levels;
    UIBarButtonItem *_save, *_options;
    NSString *_status;
    WQRowCursor *_cursor;
    BOOL _more;
    NSOperationQueue *_rowQueue;
    NSUInteger _rowGeneration;
    BOOL _refreshing, _selecting, _wireOnly;
    NSMutableArray<id<WQEditableField>> *_jsonScope;
    NSString *_rootFieldsTitle;
    WQProtobuf *_typeTarget;
}

- (void)dealloc { [_rowQueue cancelAllOperations]; }

- (instancetype)initWithPath:(NSString *)path protobuf:(BOOL)protobuf readOnly:(BOOL)readOnly
{
    return [self initWithPath:path format:protobuf ? WQStructuredProtobuf : WQStructuredJSON readOnly:readOnly];
}
- (instancetype)initWithPath:(NSString *)path format:(WQStructuredFormat)format readOnly:(BOOL)readOnly
{
    if ((self = [super initWithStyle:UITableViewStyleInsetGrouped])) {
        _path = [path copy]; _format = format; _readOnly = readOnly || format == WQStructuredInspector;
        self.title = path.lastPathComponent;
    }
    return self;
}

- (void)useDetectedDocument:(id<WQFieldDocument>)document version:(NSDictionary *)version
{
    _document = document;
    _version = [version copy];
    if (self.protobufDocument.recoveredPreview) _readOnly = YES;
}

- (instancetype)initWithDocument:(id<WQFieldDocument>)document readOnly:(BOOL)readOnly apply:(BOOL (^)(NSData *))apply
{
    if ((self = [super initWithStyle:UITableViewStyleInsetGrouped])) {
        _document = document; _readOnly = readOnly; _apply = [apply copy];
    }
    return self;
}

- (void)viewDidLoad
{
    [super viewDidLoad];
    _rows = [NSMutableArray array];
    _levels = [NSMutableArray array];
    _expanded = [NSMutableSet set];
    _jsonScope = [NSMutableArray array];
    _rootFieldsTitle = [self.title copy];
    _rowQueue = [NSOperationQueue new];
    _rowQueue.maxConcurrentOperationCount = 1;
    self.tableView.estimatedRowHeight = 52;
    _search = [[UISearchBar alloc] initWithFrame:CGRectMake(0, 0, self.view.bounds.size.width, 48)];
    _search.placeholder = WQLocalized(@"Search");
    _search.autocapitalizationType = UITextAutocapitalizationTypeNone;
    _search.autocorrectionType = UITextAutocorrectionTypeNo;
    [_search.searchTextField addTarget:self action:@selector(refresh) forControlEvents:UIControlEventEditingChanged];
    self.navigationItem.largeTitleDisplayMode = UINavigationItemLargeTitleDisplayModeNever;
    UIBarButtonItem *find = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemSearch target:self action:@selector(find)];
    _save = [[UIBarButtonItem alloc] initWithTitle:WQLocalized(_apply ? @"Set" : @"Save") style:wq_primary_button_style() target:self action:@selector(save)];
    self.navigationItem.rightBarButtonItems = _readOnly ? @[find] : @[_save, find];
    [self updateOptions];
    __weak typeof(self) weakSelf = self;
    if (_apply) [self updateJSONNavigation];
    else self.navigationItem.backAction = [UIAction actionWithHandler:^(UIAction *__unused a) {
        [weakSelf confirmLeaveThen:^{ [weakSelf.navigationController popViewControllerAnimated:YES]; }];
    }];
    if (!_document) [self loadDocument];
    [self updateEmptyState];
    [self refresh];
}

- (void)loadDocument
{
    _status = WQLocalized(@"Loading…");
    NSString *path = _path;
    WQStructuredFormat format = _format;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSDictionary *version = wq_file_version(path);
        NSUInteger limit = (format == WQStructuredProtobuf || format == WQStructuredBase64) ? 4 * 1024 * 1024 : format == WQStructuredMessagePack ? 16 * 1024 * 1024 : format == WQStructuredInspector ? WQInspectorMaxBytes : WQJSONMaxBytes;
        NSData *data = WQEditorReadFile(path, limit + 1, NULL);
        BOOL stable = version && [version isEqual:wq_file_version(path)];
        id<WQFieldDocument> doc = nil;
        if (stable && data.length <= limit && data) {
            if (format == WQStructuredProtobuf) doc = [WQProtobuf documentWithData:data] ?: [WQProtobuf productMapPreviewWithData:data];
            else if (format == WQStructuredMessagePack) doc = [WQMessagePack documentWithData:data];
            else if (format == WQStructuredBase64) doc = [WQBase64Document documentWithData:data];
            else if (format == WQStructuredInspector) doc = [WQBinaryInspector documentWithData:data];
            else doc = [WQJSONDocument documentWithData:data];
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            self->_document = doc;
            self->_version = version;
            if (self.protobufDocument.recoveredPreview) self->_readOnly = YES;
            [self updateOptions];
            if (!stable) self->_status = WQLocalized(@"The file changed while it was being read. Open it again.");
            else if (!data) self->_status = WQLocalized(@"Cannot open this file.");
            else if (data.length > limit) self->_status = [NSString stringWithFormat:@"Document exceeds the %lu MiB editor limit.", (unsigned long)(limit / (1024 * 1024))];
            else self->_status = doc ? nil : @"Invalid or unsupported structured document. Use Open As Hex/Text to inspect the original.";
            [self refresh];
        });
    });
}

- (void)close { if (!_saving) [self dismissViewControllerAnimated:YES completion:nil]; }

- (WQProtobuf *)protobufDocument
{
    return [_document isKindOfClass:WQProtobuf.class] ? (WQProtobuf *)_document : nil;
}

- (void)updateOptions
{
    if (_wireOnly) return;
    WQProtobuf *protobuf = [self protobufDocument];
    BOOL protobufEditor = !protobuf.recoveredPreview && (protobuf || (_path && _format == WQStructuredProtobuf));
    if (!self.openAsText && !self.openAsHex && !protobufEditor) return;
    __weak typeof(self) weak = self;
    NSMutableArray *actions = [NSMutableArray array];
    if (protobuf.configurationFields && !protobuf.recoveredPreview) [actions addObject:[self showWireActionFor:protobuf]];
    if (protobufEditor) [actions addObject:[self typeImportActionFor:nil]];
    if (self.openAsText) [actions addObject:[UIAction actionWithTitle:@"Open as Text" image:[UIImage systemImageNamed:@"doc.plaintext"] identifier:nil handler:^(UIAction *__unused a) { [weak confirmLeaveThen:weak.openAsText]; }]];
    if (self.openAsHex) [actions addObject:[UIAction actionWithTitle:@"Open as Hex" image:[UIImage systemImageNamed:@"number"] identifier:nil handler:^(UIAction *__unused a) { [weak confirmLeaveThen:weak.openAsHex]; }]];
    UIMenu *menu = [UIMenu menuWithTitle:protobufEditor ? @"Protobuf" : @"Open As" children:actions];
    if (_options) _options.menu = menu;
    else {
        _options = [[UIBarButtonItem alloc] initWithImage:[UIImage systemImageNamed:@"ellipsis.circle"] menu:menu];
        self.navigationItem.rightBarButtonItems = [self.navigationItem.rightBarButtonItems arrayByAddingObject:_options];
    }
}

- (UIAction *)showWireActionFor:(WQProtobuf *)doc
{
    __weak typeof(self) weak = self;
    return [UIAction actionWithTitle:@"Show Wire Fields" image:[UIImage systemImageNamed:@"list.bullet.indent"]
                        identifier:nil handler:^(UIAction *__unused action) { [weak showWireFields:doc]; }];
}

- (void)showWireFields:(WQProtobuf *)doc
{
    if (_saving || _refreshing || _selecting || !doc) return;
    _selecting = YES;
    _save.enabled = NO;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        WQProtobuf *snapshot = [WQProtobuf documentWithData:doc.encodedData];
        dispatch_async(dispatch_get_main_queue(), ^{
            self->_selecting = NO;
            self->_save.enabled = self->_dirty && !self->_readOnly && !self->_refreshing;
            if (self.navigationController.topViewController != self) return;
            if (!snapshot) {
                wq_alert(self, @"Cannot open this file.", @"Could not build the Protobuf wire view.");
                return;
            }
            WQFieldsController *reader = [[WQFieldsController alloc] initWithDocument:snapshot readOnly:YES apply:nil];
            reader->_wireOnly = YES;
            reader.title = @"Protobuf Wire Fields";
            [self.navigationController pushViewController:reader animated:YES];
        });
    });
}

- (UIAction *)typeImportActionFor:(WQProtobuf *)target
{
    __weak typeof(self) weak = self;
    return [UIAction actionWithTitle:@"Import Protobuf Type Definitions…" image:[UIImage systemImageNamed:@"doc.badge.plus"]
        identifier:nil handler:^(UIAction *__unused action) {
            WQFieldsController *owner = weak;
            if (!owner) return;
            WQProtobuf *doc = target;
            if (!doc && [owner->_document isKindOfClass:WQProtobuf.class]) doc = (WQProtobuf *)owner->_document;
            [owner importTypesInto:doc];
        }];
}

- (void)importTypesInto:(WQProtobuf *)target
{
    if (!target || _saving || _refreshing || _selecting || _typeTarget) return;
    _typeTarget = target;
    UIDocumentPickerViewController *picker = [[UIDocumentPickerViewController alloc] initForOpeningContentTypes:@[UTTypeJSON] asCopy:YES];
    picker.delegate = self;
    [self presentViewController:picker animated:YES completion:nil];
}

- (void)documentPickerWasCancelled:(UIDocumentPickerViewController *)picker
{
    (void)picker;
    _typeTarget = nil;
}

- (void)documentPicker:(UIDocumentPickerViewController *)picker didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls
{
    (void)picker;
    WQProtobuf *target = _typeTarget;
    _typeTarget = nil;
    NSURL *url = urls.firstObject;
    if (!url || !target || _saving || _refreshing) return;
    _saving = YES;
    _save.enabled = NO;
    _search.searchTextField.enabled = NO;
    self.tableView.userInteractionEnabled = NO;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        BOOL scoped = [url startAccessingSecurityScopedResource];
        NSData *json = WQEditorReadFile(url.path, 1024 * 1024 + 1, NULL);
        if (scoped) [url stopAccessingSecurityScopedResource];
        BOOL applied = [target applyTypeDefinitionsFromJSON:json];
        dispatch_async(dispatch_get_main_queue(), ^{
            self->_saving = NO;
            self->_search.searchTextField.enabled = YES;
            self.tableView.userInteractionEnabled = YES;
            if (!applied) {
                self->_status = @"The type definitions are invalid or incompatible with this message.";
            } else {
                self->_status = nil;
                [self->_expanded removeAllObjects];
                [self updateOptions];
            }
            [self refresh];
        });
    });
}

- (UIContextMenuConfiguration *)tableView:(UITableView *)tableView
    contextMenuConfigurationForRowsAtIndexPaths:(NSArray<NSIndexPath *> *)paths point:(CGPoint)point
{
    (void)tableView;
    (void)point;
    if (_saving || _refreshing || paths.count != 1 || (NSUInteger)paths.firstObject.row >= _rows.count) return nil;
    id<WQEditableField> field = _rows[(NSUInteger)paths.firstObject.row];
    WQProtobuf *doc = [field respondsToSelector:@selector(protobufPayload)] ? field.protobufPayload : nil;
    if (!doc) return nil;
    UIAction *action = [self typeImportActionFor:doc];
    NSArray *actions = doc.configurationFields ? @[[self showWireActionFor:doc], action] : @[action];
    return [UIContextMenuConfiguration configurationWithIdentifier:nil previewProvider:nil
        actionProvider:^UIMenu *(NSArray<UIMenuElement *> *__unused suggested) {
            return [UIMenu menuWithChildren:actions];
        }];
}

- (void)find
{
    if (_saving) return;
    self.tableView.tableHeaderView = _search;
    [self.tableView setContentOffset:CGPointMake(0, -self.tableView.adjustedContentInset.top) animated:NO];
    [_search becomeFirstResponder];
}

- (void)refresh
{
    [_rowQueue cancelAllOperations];
    ++_rowGeneration;
    _cursor = [WQRowCursor new];
    _cursor.query = [_search.text copy] ?: @"";
    _cursor.expanded = [_expanded copy];
    _cursor.stack = [NSMutableArray array];
    // Build the first frame on the worker as document.fields may decode a root.
    [self loadPage:YES];
}
- (void)loadPage:(BOOL)first
{
    NSUInteger generation = _rowGeneration;
    _refreshing = YES;
    _save.enabled = NO;
    WQRowCursor *cursor = _cursor;
    id<WQFieldDocument> doc = _document;
    id<WQEditableField> scope = _jsonScope.lastObject;
    NSArray *flatProperties = _wireOnly ? nil : self.protobufDocument.configurationFields;
    if (flatProperties) cursor.pageSize = NSUIntegerMax;
    __weak typeof(self) weakSelf = self;
    NSBlockOperation *op = [NSBlockOperation new];
    __weak NSBlockOperation *weakOp = op;
    [op addExecutionBlock:^{
        NSBlockOperation *running = weakOp;
        if (!running || running.cancelled) return;
        if (first) {
            WQWalkFrame *root = [WQWalkFrame new];
            root.items = scope ? scope.children : (flatProperties ?: doc.fields);
            [cursor.stack addObject:root];
        }
        NSMutableArray *rows = [NSMutableArray array], *levels = [NSMutableArray array];
        [cursor readPage:rows levels:levels operation:running];
        if (running.cancelled) return;
        BOOL more = cursor.stack.count > 0;
        dispatch_async(dispatch_get_main_queue(), ^{
            WQFieldsController *owner = weakSelf;
            if (!owner || generation != owner->_rowGeneration) return;
            if (first) { owner->_rows = rows; owner->_levels = levels; }
            else { [owner->_rows addObjectsFromArray:rows]; [owner->_levels addObjectsFromArray:levels]; }
            owner->_more = more;
            owner->_refreshing = NO;
            owner->_save.enabled = owner->_document && owner->_dirty && !owner->_saving && !owner->_readOnly;
            [owner updateEmptyState];
            [owner.tableView reloadData];
        });
    }];
    [_rowQueue addOperation:op];
}
- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section
{
    return (NSInteger)_rows.count + (_more ? 1 : 0);
}
- (BOOL)isJSONEditor { return (_path && _format == WQStructuredJSON) || [_document isKindOfClass:WQJSONDocument.class]; }

- (void)updateEmptyState
{
    if (_rows.count || _more) { self.tableView.backgroundView = nil; return; }
    UILabel *label = [UILabel new];
    label.font = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
    label.textColor = UIColor.secondaryLabelColor;
    label.textAlignment = NSTextAlignmentCenter;
    label.numberOfLines = 0;
    label.text = _status ?: (_search.text.length ? @"No matching fields" : @"No fields");
    self.tableView.backgroundView = label;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section
{
    (void)tableView;
    (void)section;
    return self.protobufDocument.recoveredPreview ? WQLocalized(@"read only") : nil;
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section
{
    (void)tableView;
    (void)section;
    return _rows.count ? _status : nil;
}

- (void)updateJSONNavigation
{
    id<WQEditableField> node = _jsonScope.lastObject;
    self.title = node ? node.title : _rootFieldsTitle;
    if (_jsonScope.count) {
        self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc] initWithImage:[UIImage systemImageNamed:@"chevron.left"]
            style:UIBarButtonItemStylePlain target:self action:@selector(goToParentField)];
        self.navigationItem.leftBarButtonItem.accessibilityLabel = @"Parent Group";
    } else if (_apply) {
        self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemCancel target:self action:@selector(close)];
    } else self.navigationItem.leftBarButtonItem = nil;
}

- (void)goToParentField
{
    if (_saving || !_jsonScope.count) return;
    [_jsonScope removeLastObject];
    _search.text = @"";
    [self updateJSONNavigation];
    [self refresh];
}

static BOOL WQFieldIsBoolean(id<WQEditableField> field)
{
    NSString *kind = field.kind;
    return ([kind isEqual:@"Boolean"] || [kind isEqual:@"bool"]) &&
        ([field.text isEqual:@"true"] || [field.text isEqual:@"false"]);
}

static NSString *WQFieldSummary(id<WQEditableField> field, NSArray *children, BOOL boolean, BOOL fullText)
{
    NSString *kind = boolean ? @"Boolean" : field.kind;
    NSString *value;
    if (children) {
        NSString *countFormat = ([kind isEqual:@"Object"] || [kind isEqual:@"Dictionary"]) ? @"%lu keys" : @"%lu items";
        if ([kind isEqual:@"Object"]) kind = @"Dictionary";
        value = WQLocalizedFormat(countFormat, (unsigned long)children.count);
    } else if (boolean) {
        value = WQLocalized([field.text isEqual:@"true"] ? @"YES" : @"NO");
    } else {
        NSString *text = field.text;
        value = text.length ? (fullText ? text : WQPBoundedStringPreview(text)) : WQLocalized(@"(empty)");
    }
    NSString *summary = WQLocalizedFormat(@"%@ · %@", WQLocalized(kind), value);
    NSString *context = [field respondsToSelector:@selector(rowContext)] ? [field rowContext] : nil;
    return context.length ? [summary stringByAppendingFormat:@" · %@", context] : summary;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)path
{
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"field"]
        ?: [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:@"field"];
    cell.accessoryView = nil;
    cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    if ((NSUInteger)path.row >= _rows.count) {
        UIListContentConfiguration *more = [UIListContentConfiguration cellConfiguration];
        more.text = @"Show more";
        cell.contentConfiguration = more; cell.indentationLevel = 0; cell.accessoryType = UITableViewCellAccessoryNone;
        return cell;
    }
    id<WQEditableField> f = _rows[(NSUInteger)path.row];
    NSString *unopened = [f respondsToSelector:@selector(unopenedPreview)] ? [f unopenedPreview] : nil;
    NSArray *children = unopened ? nil : f.children;
    BOOL boolean = !unopened && !children && WQFieldIsBoolean(f);
    BOOL cacheRecord = [_document isKindOfClass:WQBinaryInspector.class] && ((WQBinaryInspector *)_document).webKitCacheRecord;
    BOOL fullText = cacheRecord || (!_wireOnly && self.protobufDocument.configurationFields != nil) || ([f respondsToSelector:@selector(searchContext)] && [f searchContext].length > 0);
    NSString *summary = unopened ?: WQFieldSummary(f, children, boolean, fullText);
    UIListContentConfiguration *content = WQPlistRowContent(f.title, summary);
    if (fullText) content.secondaryTextProperties.numberOfLines = 0;
    cell.contentConfiguration = content;
    cell.indentationWidth = 12;
    cell.indentationLevel = MIN(6, _levels[(NSUInteger)path.row].integerValue);
    cell.accessoryType = children ? UITableViewCellAccessoryDisclosureIndicator : UITableViewCellAccessoryNone;
    if (boolean) {
        UISwitch *toggle = WQPlistRowToggle(f.title, [f.text isEqual:@"true"], !_readOnly && !_saving && !_refreshing);
        __weak typeof(self) weak = self;
        __weak UITableViewCell *weakCell = cell;
        [toggle addAction:[UIAction actionWithHandler:^(UIAction *action) {
            [weak changeBoolean:(UISwitch *)action.sender field:f cell:weakCell];
        }] forControlEvents:UIControlEventValueChanged];
        cell.accessoryView = toggle;
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
    }
    return cell;
}

- (void)changeBoolean:(UISwitch *)toggle field:(id<WQEditableField>)field cell:(UITableViewCell *)cell
{
    if (_readOnly || _saving || _refreshing || _selecting || ![field setEditedText:toggle.on ? @"true" : @"false"]) {
        toggle.on = [field.text isEqual:@"true"];
        return;
    }
    _dirty = YES;
    _save.enabled = YES;
    UIListContentConfiguration *content = (UIListContentConfiguration *)cell.contentConfiguration;
    content.secondaryText = WQFieldSummary(field, nil, YES, NO);
    cell.contentConfiguration = content;
    if (_search.text.length) [self refresh];
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)path
{
    [tableView deselectRowAtIndexPath:path animated:YES];
    if (_saving || _refreshing || _selecting) return;
    if ((NSUInteger)path.row >= _rows.count) { [self loadPage:NO]; return; }
    [_search resignFirstResponder];
    id<WQEditableField> field = _rows[(NSUInteger)path.row];
    _selecting = YES;
    _save.enabled = NO;
    NSUInteger generation = _rowGeneration;
    __weak typeof(self) weak = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        BOOL group = field.children != nil;
        NSMutableArray *pages = group ? nil : WQTextPages(field.text ?: @"", 8192);
        dispatch_async(dispatch_get_main_queue(), ^{
            WQFieldsController *owner = weak;
            if (!owner) return;
            owner->_selecting = NO;
            if (generation != owner->_rowGeneration || !owner.view.window || owner.presentedViewController) return;
            owner->_save.enabled = owner->_dirty && !owner->_readOnly;
            [owner openField:field group:group pages:pages];
        });
    });
}

- (void)openField:(id<WQEditableField>)field group:(BOOL)group pages:(NSMutableArray *)pages
{
    if (group) {
        if ([self isJSONEditor]) {
            [_jsonScope addObject:field];
            [self updateJSONNavigation];
        } else if ([_expanded containsObject:field]) [_expanded removeObject:field];
        else [_expanded addObject:field];
        _search.text = @"";
        [self refresh];
        return;
    }
    if (WQFieldIsBoolean(field)) return;
    WQFieldValueController *editor = [WQFieldValueController new];
    editor.field = field;
    editor.pages = pages;
    editor.readOnly = _readOnly;
    __weak typeof(self) weakSelf = self;
    editor.applied = ^{
        WQFieldsController *owner = weakSelf;
        if (owner) { owner->_dirty = YES; [owner refresh]; }
    };
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:editor];
    nav.modalInPresentation = YES;
    [self presentViewController:nav animated:YES completion:nil];
}

- (BOOL)wq_needsLeaveConfirmation { return _dirty || _saving; }
- (void)confirmLeaveThen:(void (^)(void))proceed
{
    if (_saving) return;
    if (!_dirty) { proceed(); return; }
    UIAlertController *a = wq_alert_controller(@"Discard changes?", nil, UIAlertControllerStyleAlert);
    [a addAction:wq_alert_action(@"Keep Editing", UIAlertActionStyleCancel, nil)];
    [a addAction:wq_alert_action(@"Discard", UIAlertActionStyleDestructive, ^(UIAlertAction *__unused action) { proceed(); })];
    [self presentViewController:a animated:YES completion:nil];
}

// A candidate must be readable by its own codec and round-trip byte for
// byte before reaching the file mutation API. This checks the binary
// representation, not application-specific semantic constraints.
static BOOL WQValidateCandidate(id<WQFieldDocument> original, NSData *data)
{
    if (!data) return NO;
    id<WQFieldDocument> parsed = nil;
    if ([original isKindOfClass:WQJSONDocument.class]) parsed = [WQJSONDocument documentWithData:data];
    else if ([original isKindOfClass:WQProtobuf.class]) {
        WQProtobuf *source = (WQProtobuf *)original;
        WQProtobuf *candidate = [WQProtobuf documentWithData:data];
        if (source.configurationFields.count != candidate.configurationFields.count) return NO;
        parsed = candidate;
    }
    else if ([original isKindOfClass:WQMessagePack.class]) parsed = [WQMessagePack documentWithData:data];
    else if ([original isKindOfClass:WQBase64Document.class]) parsed = [WQBase64Document documentWithData:data];
    return parsed && [parsed.encodedData isEqual:data];
}

- (void)performSave
{
    if (_saving || _refreshing || _selecting || !_dirty || _readOnly) return;
    _saving = YES;
    _save.enabled = NO;
    _search.searchTextField.enabled = NO;
    self.tableView.userInteractionEnabled = NO;
    NSString *path = _path;
    NSDictionary *version = _version;
    id<WQFieldDocument> doc = _document;
    BOOL embedded = _apply != nil;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSData *data = [doc encodedData];
        BOOL valid = WQValidateCandidate(doc, data);
        NSString *error = nil;
        NSDictionary *saved = nil;
        BOOL ok = valid;
        if (valid && !embedded) {
            int fd = open(path.fileSystemRepresentation, O_WRONLY | O_NOFOLLOW | O_NONBLOCK);
            ok = fd >= 0 && wq_write_if_unchanged_get_version(path, data, version, &saved, &error);
            if (fd >= 0) close(fd);
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            self->_saving = NO;
            self->_search.searchTextField.enabled = YES;
            self.tableView.userInteractionEnabled = YES;
            BOOL applied = embedded ? (valid && self->_apply(data)) : ok;
            if (applied && embedded) { self->_dirty = NO; [self close]; return; }
            if (applied) { self->_dirty = NO; self->_version = saved; }
            self->_status = applied ? nil : !valid ? @"Cannot encode or validate candidate. Original preserved." : error ?: WQLocalized(@"Save failed");
            [self refresh];
        });
    });
}

- (void)save
{
    if (_readOnly || _saving || _refreshing || _selecting || !_dirty) return;
    if (_apply) { [self performSave]; return; }
    UIAlertController *a = wq_alert_controller(@"Save changes?", WQVerbatim(_path), UIAlertControllerStyleAlert);
    [a addAction:wq_alert_action(@"Cancel", UIAlertActionStyleCancel, nil)];
    [a addAction:wq_alert_action(@"Save", UIAlertActionStyleDefault, ^(UIAlertAction *__unused action) { [self performSave]; })];
    [self presentViewController:a animated:YES completion:nil];
}
@end
