// Shared presentation for expanded editor rows and monospaced document text.
#import <UIKit/UIKit.h>
#import "WQLocalization.h"
#import "WQTextSupport.h"

static inline NSInteger WQEditorFontSize(void)
{
    NSInteger size = [NSUserDefaults.standardUserDefaults integerForKey:@"WQEditorFontSize"];
    return size >= 11 && size <= 20 ? size : 13;
}

static inline UIFont *WQEditorFont(UIFontWeight weight, BOOL monospaced, BOOL detail)
{
    CGFloat size = WQEditorFontSize() - (detail ? 1 : 0);
    UIFont *font = monospaced ? [UIFont monospacedSystemFontOfSize:size weight:weight] : [UIFont systemFontOfSize:size weight:weight];
    return [[UIFontMetrics metricsForTextStyle:UIFontTextStyleFootnote] scaledFontForFont:font];
}

static inline UIMenu *WQEditorFontMenu(void (^changed)(void))
{
    UIDeferredMenuElement *choices = [UIDeferredMenuElement elementWithUncachedProvider:
        ^(void (^finish)(NSArray<UIMenuElement *> *)) {
            NSMutableArray<UIMenuElement *> *items = [NSMutableArray array];
            for (NSNumber *size in @[@11, @13, @16, @20]) {
                UIAction *action = [UIAction actionWithTitle:[NSString stringWithFormat:@"%@ pt", size]
                    image:nil identifier:nil handler:^(UIAction *__unused selected) {
                        [NSUserDefaults.standardUserDefaults setInteger:size.integerValue forKey:@"WQEditorFontSize"];
                        changed();
                    }];
                action.state = size.integerValue == WQEditorFontSize() ? UIMenuElementStateOn : UIMenuElementStateOff;
                [items addObject:action];
            }
            finish(items);
        }];
    return [UIMenu menuWithTitle:WQLocalized(@"Font Size") image:[UIImage systemImageNamed:@"textformat.size"]
                     identifier:nil options:0 children:@[choices]];
}

static inline UIColor *WQEditorMatchColor(void)
{
    return [UIColor.systemYellowColor colorWithAlphaComponent:0.42];
}

static inline NSAttributedString *WQEditorHighlighted(NSString *text, NSString *query)
{
    NSRange match = WQEditorMatchRange(text, query, NSMakeRange(0, text.length));
    if (match.location == NSNotFound) return nil;
    NSMutableAttributedString *result = [[NSMutableAttributedString alloc] initWithString:text];
    UIColor *color = WQEditorMatchColor();
    while (match.location != NSNotFound) {
        [result addAttribute:NSBackgroundColorAttributeName value:color range:match];
        NSUInteger start = NSMaxRange(match);
        match = WQEditorMatchRange(text, query, NSMakeRange(start, text.length - start));
    }
    return result;
}

// Expose matches in long values without making expanded lists as tall as the document.
static inline NSString *WQEditorValuePreview(NSString *value, NSString *query)
{
    if (!value.length) return value;
    NSString *text = [[value stringByReplacingOccurrencesOfString:@"\r\n" withString:@" "] stringByReplacingOccurrencesOfString:@"\n" withString:@" "];
    text = [text stringByReplacingOccurrencesOfString:@"\r" withString:@" "];
    if (text.length <= 135) return text;
    NSRange match = WQEditorMatchRange(text, query, NSMakeRange(0, text.length));
    NSUInteger start = match.location != NSNotFound && match.location > 24 ? match.location - 24 : 0;
    NSUInteger length = MAX((NSUInteger)96, match.length + (start ? 28 : 12));
    NSRange preview = [text rangeOfComposedCharacterSequencesForRange:NSMakeRange(start, MIN(length, text.length - start))];
    return [NSString stringWithFormat:@"%@%@%@", preview.location ? @"…" : @"",
        [text substringWithRange:preview], NSMaxRange(preview) < text.length ? @"…" : @""];
}

static inline UIListContentConfiguration *WQPlistRowContent(NSString *name, NSString *summary, BOOL group, NSString *query)
{
    UIListContentConfiguration *content = [UIListContentConfiguration subtitleCellConfiguration];
    content.directionalLayoutMargins = NSDirectionalEdgeInsetsMake(6, 12, 6, 12);
    content.textToSecondaryTextVerticalPadding = 2;
    content.text = name;
    content.textProperties.font = WQEditorFont(group ? UIFontWeightSemibold : UIFontWeightMedium, NO, NO);
    content.textProperties.numberOfLines = 0;
    content.textProperties.lineBreakMode = NSLineBreakByCharWrapping;
    NSAttributedString *highlightedName = WQEditorHighlighted(name, query);
    if (highlightedName) content.attributedText = highlightedName;
    content.secondaryText = summary;
    content.secondaryTextProperties.font = WQEditorFont(UIFontWeightRegular, NO, YES);
    content.secondaryTextProperties.numberOfLines = 3;
    content.secondaryTextProperties.color = UIColor.secondaryLabelColor;
    NSAttributedString *highlightedSummary = WQEditorHighlighted(summary, query);
    if (highlightedSummary) content.secondaryAttributedText = highlightedSummary;
    return content;
}

static inline void WQPlistRowIndent(UITableViewCell *cell, NSInteger depth)
{
    cell.indentationWidth = 7;
    cell.indentationLevel = MIN(5, depth);
}

static inline UISwitch *WQPlistRowToggle(NSString *name, BOOL on, BOOL enabled)
{
    UISwitch *control = [UISwitch new];
    control.preferredStyle = UISwitchStyleSliding;
    control.accessibilityLabel = name;
    control.on = on;
    control.enabled = enabled;
    return control;
}

static inline void WQEditorSearchInput(UISearchBar *search)
{
    search.autocorrectionType = UITextAutocorrectionTypeNo;
    search.autocapitalizationType = UITextAutocapitalizationTypeNone;
    search.spellCheckingType = UITextSpellCheckingTypeNo;
    search.smartDashesType = UITextSmartDashesTypeNo;
    search.smartQuotesType = UITextSmartQuotesTypeNo;
    search.searchBarStyle = UISearchBarStyleMinimal;
}
