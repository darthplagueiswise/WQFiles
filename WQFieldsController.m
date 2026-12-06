#import "WQFieldsController.h"
#import "WQEditorFile.h"
#import "WQProtobuf.h"
#import "WQPlistEditorSupport.h"
#import "WQAccess.h"
#import "WQUI.h"
#import <fcntl.h>
#import <unistd.h>

@interface WQFieldValueController : UIViewController
@property (nonatomic, strong) id<WQEditableField> field;
@property (nonatomic, copy) void (^applied)(void);
@property (nonatomic, strong) UITextView *editor;
@property (nonatomic) BOOL readOnly;
@end

@implementation WQFieldValueController
- (void)viewDidLoad
{
    [super viewDidLoad];
    self.title = self.field.title;
    self.navigationItem.prompt = self.field.kind;
    self.view.backgroundColor = UIColor.systemBackgroundColor;
    self.editor = [UITextView new];
    self.editor.text = self.field.text;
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
}
- (void)find { [self.editor.findInteraction presentFindNavigatorShowingReplace:NO]; }
- (void)close { [self dismissViewControllerAnimated:YES completion:nil]; }
- (void)apply
{
    if (![self.editor.text isEqualToString:self.field.text]) {
        if (![self.field setEditedText:self.editor.text]) {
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

@implementation WQFieldsController {
    id<WQFieldDocument> _document;
    NSString *_path;
    BOOL _protobuf, _readOnly, _dirty, _saving;
    NSDictionary *_version;
    BOOL (^_apply)(NSData *);
    UISearchBar *_search;
    NSMutableSet *_expanded;
    NSMutableArray<id<WQEditableField>> *_rows;
    NSMutableArray<NSNumber *> *_levels;
    UIBarButtonItem *_save;
    NSString *_status;
}

- (instancetype)initWithPath:(NSString *)path protobuf:(BOOL)protobuf readOnly:(BOOL)readOnly
{
    if ((self = [super initWithStyle:UITableViewStyleInsetGrouped])) {
        _path = [path copy]; _protobuf = protobuf; _readOnly = readOnly;
        self.title = path.lastPathComponent;
    }
    return self;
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
    _search = [[UISearchBar alloc] initWithFrame:CGRectMake(0, 0, self.view.bounds.size.width, 48)];
    _search.placeholder = WQLocalized(@"Search");
    _search.autocapitalizationType = UITextAutocapitalizationTypeNone;
    _search.autocorrectionType = UITextAutocorrectionTypeNo;
    [_search.searchTextField addTarget:self action:@selector(refresh) forControlEvents:UIControlEventEditingChanged];
    self.navigationItem.largeTitleDisplayMode = UINavigationItemLargeTitleDisplayModeNever;
    UIBarButtonItem *find = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemSearch target:self action:@selector(find)];
    _save = [[UIBarButtonItem alloc] initWithTitle:WQLocalized(_apply ? @"Set" : @"Save") style:wq_primary_button_style() target:self action:@selector(save)];
    self.navigationItem.rightBarButtonItems = _readOnly ? @[find] : @[_save, find];
    __weak typeof(self) weakSelf = self;
    if (_apply) self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemCancel target:self action:@selector(close)];
    else self.navigationItem.backAction = [UIAction actionWithHandler:^(UIAction *__unused a) {
        [weakSelf confirmLeaveThen:^{ [weakSelf.navigationController popViewControllerAnimated:YES]; }];
    }];
    if (!_document) [self loadDocument];
    [self refresh];
}

- (void)loadDocument
{
    _status = WQLocalized(@"Loading…");
    NSString *path = _path;
    BOOL protobuf = _protobuf;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSDictionary *version = wq_file_version(path);
        NSData *data = WQEditorReadFile(path, 4 * 1024 * 1024 + 1, NULL);
        BOOL stable = version && [version isEqual:wq_file_version(path)];
        id<WQFieldDocument> doc = nil;
        if (stable && data) doc = protobuf ? (id)[WQProtobuf documentWithData:data] : [WQJSONDocument documentWithData:data];
        dispatch_async(dispatch_get_main_queue(), ^{
            self->_document = doc;
            self->_version = version;
            if (!stable) self->_status = WQLocalized(@"The file changed while it was being read. Open it again.");
            else if (!data) self->_status = WQLocalized(@"Cannot open this file.");
            else if (data.length > 4 * 1024 * 1024) self->_status = @"The structured editor supports documents up to 4 MiB.";
            else self->_status = doc ? nil : (protobuf ? @"Invalid or unsupported Protobuf message." : @"Invalid or unsupported JSON document.");
            [self refresh];
        });
    });
}

- (void)close { [self dismissViewControllerAnimated:YES completion:nil]; }

- (void)find
{
    self.tableView.tableHeaderView = _search;
    [self.tableView setContentOffset:CGPointMake(0, -self.tableView.adjustedContentInset.top) animated:NO];
    [_search becomeFirstResponder];
}

// Append a subtree speculatively; a search keeps its ancestors only when
// their title/value or a descendant matches.
- (BOOL)append:(id<WQEditableField>)field level:(NSUInteger)level query:(NSString *)q
{
    NSUInteger index = _rows.count;
    [_rows addObject:field]; [_levels addObject:@(level)];
    BOOL matches = WQPTextMatches(field.title, q) || WQPTextMatches(field.text, q);
    if (q.length || [_expanded containsObject:field]) {
        for (id child in field.children) {
            if ([self append:child level:level + 1 query:q]) matches = YES;
        }
    }
    if (q.length && !matches) { [_rows removeObjectAtIndex:index]; [_levels removeObjectAtIndex:index]; }
    return matches;
}

- (void)refresh
{
    [_rows removeAllObjects]; [_levels removeAllObjects];
    for (id field in _document.fields) [self append:field level:0 query:_search.text];
    _save.enabled = _document && _dirty && !_saving && !_readOnly;
    [self.tableView reloadData];
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section { return (NSInteger)_rows.count; }
- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section { return _status; }

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)path
{
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"field"]
        ?: [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:@"field"];
    id<WQEditableField> f = _rows[(NSUInteger)path.row];
    UIListContentConfiguration *c = [UIListContentConfiguration subtitleCellConfiguration];
    c.text = f.title;
    c.secondaryText = f.children ? [NSString stringWithFormat:@"%@ · %lu", f.kind, (unsigned long)f.children.count]
        : [NSString stringWithFormat:@"%@ · %@", f.kind, WQPBoundedStringPreview(f.text)];
    c.secondaryTextProperties.numberOfLines = 3;
    cell.contentConfiguration = c;
    cell.indentationWidth = 12;
    cell.indentationLevel = MIN(6, _levels[(NSUInteger)path.row].integerValue);
    cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)path
{
    [tableView deselectRowAtIndexPath:path animated:YES];
    if (_saving) return;
    [_search resignFirstResponder];
    id<WQEditableField> field = _rows[(NSUInteger)path.row];
    if (field.children) {
        if ([_expanded containsObject:field]) [_expanded removeObject:field];
        else [_expanded addObject:field];
        if (_search.text.length) _search.text = @"";
        [self refresh];
        return;
    }
    WQFieldValueController *editor = [WQFieldValueController new];
    editor.field = field; editor.readOnly = _readOnly;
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

- (void)save
{
    if (_readOnly || _saving || !_dirty) return;
    NSData *data = [_document encodedData];
    if (!data || (_apply && !_apply(data))) {
        _status = WQLocalized(@"Cannot encode"); [self refresh]; return;
    }
    if (_apply) { [self close]; return; }
    UIAlertController *a = wq_alert_controller(@"Save changes?", WQVerbatim(_path), UIAlertControllerStyleAlert);
    [a addAction:wq_alert_action(@"Cancel", UIAlertActionStyleCancel, nil)];
    [a addAction:wq_alert_action(@"Save", UIAlertActionStyleDefault, ^(UIAlertAction *__unused action) {
        self->_saving = YES;
        [self refresh];
        NSString *path = self->_path;
        NSDictionary *version = self->_version;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            NSString *error = nil;
            NSDictionary *saved = nil;
            int fd = open(path.fileSystemRepresentation, O_WRONLY | O_NOFOLLOW | O_NONBLOCK);
            BOOL ok = fd >= 0 && wq_write_if_unchanged_get_version(path, data, version, &saved, &error);
            if (fd >= 0) close(fd);
            dispatch_async(dispatch_get_main_queue(), ^{
                self->_saving = NO;
                if (ok) { self->_dirty = NO; self->_version = saved; }
                self->_status = ok ? nil : error ?: WQLocalized(@"Save failed");
                [self refresh];
            });
        });
    })];
    [self presentViewController:a animated:YES completion:nil];
}
@end
