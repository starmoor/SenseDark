#import "SDAmbientViews.h"
#import <QuartzCore/QuartzCore.h>
#include <math.h>

#include "SDCommon.h"
#include "SDLoc.h"
#import "SDPrefsStore.h"

const NSInteger kSDHysteresisBarTag = 90211;
const NSInteger kSDCompactSliderTag = 90212;

#pragma mark - SDHysteresisBarView

@implementation SDHysteresisBarView {
    UIView *_trackView;
    CALayer *_darkLayer;
    CALayer *_bufferLayer;
    CALayer *_lightLayer;
    CALayer *_indicatorLayer;
    UILabel *_leftLabel;
    UILabel *_midLabel;
    UILabel *_rightLabel;
    double _downLux;
    double _upLux;
    long long _liveLux; // <0 表示未就绪或已暂停
}

- (instancetype)initWithFrame:(CGRect)frame
{
    self = [super initWithFrame:frame];
    if (!self) return nil;
    self.tag = kSDHysteresisBarTag;
    self.userInteractionEnabled = NO;
    self.backgroundColor = [UIColor clearColor];
    self.isAccessibilityElement = YES;
    self.accessibilityTraits = UIAccessibilityTraitStaticText;

    _trackView = [[UIView alloc] initWithFrame:CGRectZero];
    _trackView.layer.cornerRadius = 6.0;
    _trackView.clipsToBounds = YES;
    [self addSubview:_trackView];

    _darkLayer = [CALayer layer];
    _bufferLayer = [CALayer layer];
    _lightLayer = [CALayer layer];
    [_trackView.layer addSublayer:_darkLayer];
    [_trackView.layer addSublayer:_bufferLayer];
    [_trackView.layer addSublayer:_lightLayer];

    _indicatorLayer = [CALayer layer];
    _indicatorLayer.cornerRadius = 8.0;
    _indicatorLayer.borderWidth = 2.0;
    _indicatorLayer.shadowColor = [UIColor blackColor].CGColor;
    _indicatorLayer.shadowOpacity = 0.24f;
    _indicatorLayer.shadowRadius = 2.0;
    _indicatorLayer.shadowOffset = CGSizeMake(0.0, 1.0);
    [self.layer addSublayer:_indicatorLayer];

    UIFont *baseCaption = [UIFont monospacedDigitSystemFontOfSize:11.5 weight:UIFontWeightRegular];
    UIFont *captionFont = [[UIFontMetrics metricsForTextStyle:UIFontTextStyleCaption2]
        scaledFontForFont:baseCaption maximumPointSize:16.0];
    UIColor *captionColor = [UIColor secondaryLabelColor];

    _leftLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    _leftLabel.font = captionFont;
    _leftLabel.adjustsFontForContentSizeCategory = YES;
    _leftLabel.textColor = captionColor;
    _leftLabel.text = @"0";
    _leftLabel.isAccessibilityElement = NO;
    [self addSubview:_leftLabel];

    _midLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    _midLabel.font = captionFont;
    _midLabel.adjustsFontForContentSizeCategory = YES;
    _midLabel.textColor = captionColor;
    _midLabel.textAlignment = NSTextAlignmentCenter;
    _midLabel.isAccessibilityElement = NO;
    [self addSubview:_midLabel];

    _rightLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    _rightLabel.font = captionFont;
    _rightLabel.adjustsFontForContentSizeCategory = YES;
    _rightLabel.textColor = captionColor;
    _rightLabel.textAlignment = NSTextAlignmentRight;
    _rightLabel.text = [NSString stringWithFormat:@"%d+", (int)SDMAX_UP];
    _rightLabel.isAccessibilityElement = NO;
    [self addSubview:_rightLabel];

    _downLux = SDDEF_DOWN;
    _upLux = SDDEF_UP;
    _liveLux = -1;
    [self applyZoneColors];
    return self;
}

- (void)applyZoneColors
{
    BOOL isDark = (self.traitCollection.userInterfaceStyle == UIUserInterfaceStyleDark);
    UIColor *darkZone = isDark
        ? [UIColor colorWithRed:0.22 green:0.30 blue:0.56 alpha:1.0]
        : [UIColor colorWithRed:0.114 green:0.153 blue:0.310 alpha:1.0];
    UIColor *bufferZone = [[UIColor secondaryLabelColor] colorWithAlphaComponent:(isDark ? 0.30 : 0.22)];
    UIColor *lightZone = isDark
        ? [UIColor colorWithRed:0.83 green:0.70 blue:0.31 alpha:1.0]
        : [UIColor colorWithRed:0.906 green:0.788 blue:0.420 alpha:1.0];
    UIColor *indicator = [UIColor systemBlueColor];

    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    _darkLayer.backgroundColor = darkZone.CGColor;
    _bufferLayer.backgroundColor = bufferZone.CGColor;
    _lightLayer.backgroundColor = lightZone.CGColor;
    _indicatorLayer.backgroundColor = indicator.CGColor;
    _indicatorLayer.borderColor = [UIColor whiteColor].CGColor;
    [CATransaction commit];
}

- (void)traitCollectionDidChange:(UITraitCollection *)previousTraitCollection
{
    [super traitCollectionDidChange:previousTraitCollection];
    [self applyZoneColors];
}

- (void)updateDownLux:(double)downLux upLux:(double)upLux liveLux:(long long)liveLux
{
    _downLux = SDClampDouble(downLux, SDMIN_DOWN, SDMAX_DOWN);
    _upLux = SDClampDouble(upLux, SDMIN_UP, SDMAX_UP);
    if (_downLux > _upLux - SDMIN_LUX_GAP) {
        _downLux = SDClampDouble(_upLux - SDMIN_LUX_GAP, SDMIN_DOWN, SDMAX_DOWN);
    }
    _liveLux = liveLux;

    NSString *dStr = SDFormatNumberStr(_downLux, YES);
    NSString *uStr = SDFormatNumberStr(_upLux, YES);
    _midLabel.text = [NSString stringWithFormat:
        SDLoc(@"深 ≤%@  |  浅 ≥%@", @"Dark ≤%@  |  Light ≥%@", @"Темн. ≤%@  |  Светл. ≥%@"),
        dStr, uStr];
    self.accessibilityLabel = SDLoc(@"亮度阈值区间", @"Brightness threshold range", @"Диапазон порогов освещенности");
    if (_liveLux >= 0) {
        self.accessibilityValue = [NSString stringWithFormat:
            SDLoc(@"深色 ≤ %@ lux，浅色 ≥ %@ lux，当前 %lld lux",
                  @"Dark at or below %@ lux, Light at or above %@ lux, current %lld lux",
                  @"Темное ≤ %@ лк, светлое ≥ %@ лк, сейчас %lld лк"),
            dStr, uStr, _liveLux];
    } else {
        self.accessibilityValue = [NSString stringWithFormat:
            SDLoc(@"深色 ≤ %@ lux，浅色 ≥ %@ lux",
                  @"Dark at or below %@ lux, Light at or above %@ lux",
                  @"Темное ≤ %@ лк, светлое ≥ %@ лк"),
            dStr, uStr];
    }
    [self layoutLayersOnly];
}

// 平方根非线性映射：将常用 0–50 lux 低亮度区间自然展开
static inline double SDLuxScaleRatio(double lux)
{
    double c = SDClampDouble(lux, 0.0, (double)SDMAX_UP);
    return sqrt(c / (double)SDMAX_UP);
}

- (void)layoutLayersOnly
{
    CGFloat w = _trackView.bounds.size.width;
    CGFloat h = _trackView.bounds.size.height;
    if (w <= 1.0 || h <= 1.0) return;

    CGFloat downX = (CGFloat)(SDLuxScaleRatio(_downLux) * w);
    if (_downLux > 0.0 && downX < 3.0) downX = 3.0;
    CGFloat upX = (CGFloat)(SDLuxScaleRatio(_upLux) * w);
    if (upX < downX + 2.0) upX = fmin(w, downX + 2.0);

    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    _darkLayer.frame = CGRectMake(0, 0, downX, h);
    _bufferLayer.frame = CGRectMake(downX, 0, fmax(0.0, upX - downX), h);
    _lightLayer.frame = CGRectMake(upX, 0, fmax(0.0, w - upX), h);

    if (_liveLux >= 0) {
        CGFloat dotSize = 16.0;
        CGFloat half = dotSize * 0.5;
        CGFloat trackX = _trackView.frame.origin.x;
        CGFloat trackMidY = CGRectGetMidY(_trackView.frame);
        CGFloat rawCenter = trackX + (CGFloat)(SDLuxScaleRatio((double)_liveLux) * w);
        CGFloat clampedCenter = fmax(trackX + 6.0, fmin(trackX + w - 6.0, rawCenter));
        _indicatorLayer.hidden = NO;
        _indicatorLayer.frame = CGRectMake(clampedCenter - half, trackMidY - half, dotSize, dotSize);
    } else {
        _indicatorLayer.hidden = YES;
    }
    [CATransaction commit];
}

- (void)layoutSubviews
{
    [super layoutSubviews];
    CGFloat pad = 16.0;
    CGFloat w = fmax(0.0, self.bounds.size.width - pad * 2.0);
    _trackView.frame = CGRectMake(pad, 17.0, w, 12.0);
    CGFloat lh = fmax(16.0, ceil(_midLabel.font.lineHeight));
    CGFloat ly = 35.0;
    _leftLabel.frame = CGRectMake(pad, ly, 36.0, lh);
    _rightLabel.frame = CGRectMake(pad + w - 46.0, ly, 46.0, lh);
    _midLabel.frame = CGRectMake(pad + 36.0, ly, fmax(0.0, w - 82.0), lh);
    [self layoutLayersOnly];
}

@end

#pragma mark - SDCompactSliderView

@implementation SDCompactSliderView

- (instancetype)initWithFrame:(CGRect)frame
{
    self = [super initWithFrame:frame];
    if (!self) return nil;
    self.tag = kSDCompactSliderTag;
    self.backgroundColor = [UIColor clearColor];

    UIFont *baseTitle = [UIFont systemFontOfSize:15.0 weight:UIFontWeightRegular];
    _titleLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    _titleLabel.font = [[UIFontMetrics metricsForTextStyle:UIFontTextStyleBody]
        scaledFontForFont:baseTitle maximumPointSize:21.0];
    _titleLabel.adjustsFontForContentSizeCategory = YES;
    _titleLabel.textColor = [UIColor labelColor];
    _titleLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    _titleLabel.isAccessibilityElement = NO;
    [self addSubview:_titleLabel];

    UIFont *baseBtn = [UIFont monospacedDigitSystemFontOfSize:14.0 weight:UIFontWeightMedium];
    _valueButton = [UIButton buttonWithType:UIButtonTypeSystem];
    _valueButton.titleLabel.font = [[UIFontMetrics metricsForTextStyle:UIFontTextStyleSubheadline]
        scaledFontForFont:baseBtn maximumPointSize:19.0];
    _valueButton.titleLabel.adjustsFontForContentSizeCategory = YES;
    _valueButton.backgroundColor = [UIColor secondarySystemFillColor];
    _valueButton.layer.cornerRadius = 7.0;
    _valueButton.clipsToBounds = YES;
    [self addSubview:_valueButton];

    _slider = [[UISlider alloc] initWithFrame:CGRectZero];
    _slider.continuous = YES;
    [self addSubview:_slider];
    return self;
}

- (void)layoutSubviews
{
    [super layoutSubviews];
    CGFloat pad = 16.0;
    CGFloat w = self.bounds.size.width;
    CGFloat topH = fmax(26.0, ceil(_titleLabel.font.lineHeight) + 6.0);
    CGSize fit = [_valueButton sizeThatFits:CGSizeMake(160.0, topH)];
    CGFloat btnW = fmax(76.0, fmin(148.0, ceil(fit.width) + 18.0));
    _valueButton.frame = CGRectMake(w - pad - btnW, 8.0, btnW, topH);
    _titleLabel.frame = CGRectMake(pad, 8.0, fmax(0.0, w - pad * 2.0 - btnW - 8.0), topH);
    _slider.frame = CGRectMake(pad, 8.0 + topH + 2.0, fmax(0.0, w - pad * 2.0), 28.0);
}

@end

#pragma mark - Cell 视图辅助

SDCompactSliderView *SDCompactSliderViewInCell(UITableViewCell *cell)
{
    if (!cell) return nil;
    UIView *v = [cell.contentView viewWithTag:kSDCompactSliderTag];
    return [v isKindOfClass:[SDCompactSliderView class]] ? (SDCompactSliderView *)v : nil;
}

void SDUpdateCompactSliderButton(SDCompactSliderView *sv, double val, NSString *unit, BOOL allowDecimal)
{
    if (!sv) return;
    NSString *title = SDFormatSliderValue(val, unit, allowDecimal);
    sv.slider.accessibilityValue = title;
    sv.valueButton.accessibilityValue = title;
    [UIView performWithoutAnimation:^{
        [sv.valueButton setTitle:title forState:UIControlStateNormal];
        [sv setNeedsLayout];
        [sv layoutIfNeeded];
    }];
}

void SDCleanupCustomAmbientViews(UITableViewCell *cell)
{
    if (!cell) return;
    BOOL hadCustom = NO;
    UIView *bar = [cell.contentView viewWithTag:kSDHysteresisBarTag];
    if (bar) { [bar removeFromSuperview]; hadCustom = YES; }
    UIView *sl = [cell.contentView viewWithTag:kSDCompactSliderTag];
    if (sl) { [sl removeFromSuperview]; hadCustom = YES; }
    if (hadCustom) {
        cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    }
}
