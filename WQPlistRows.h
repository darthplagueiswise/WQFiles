// Shared presentation for property lists and typed configuration rows.
#import <UIKit/UIKit.h>

static inline UIListContentConfiguration *WQPlistRowContent(NSString *name, NSString *summary)
{
    UIListContentConfiguration *content = [UIListContentConfiguration subtitleCellConfiguration];
    content.text = name;
    content.textProperties.numberOfLines = 0;
    content.secondaryText = summary;
    content.secondaryTextProperties.numberOfLines = 3;
    content.secondaryTextProperties.color = UIColor.secondaryLabelColor;
    return content;
}

static inline UISwitch *WQPlistRowToggle(NSString *name, BOOL on, BOOL enabled)
{
    UISwitch *control = [UISwitch new];
    control.accessibilityLabel = name;
    control.on = on;
    control.enabled = enabled;
    return control;
}
