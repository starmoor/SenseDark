#pragma once

#import <UIKit/UIKit.h>

extern const NSInteger kSDHysteresisBarTag;
extern const NSInteger kSDCompactSliderTag;

// 多色滞回阈值关系条（纯 CALayer 零位图内存）
@interface SDHysteresisBarView : UIView
- (void)updateDownLux:(double)downLux upLux:(double)upLux liveLux:(long long)liveLux;
@end

// 紧凑双层滑块视图（左图标与标题 + 右可点击数值胶囊 + 通栏滑块，零 AutoLayout 开销）
@interface SDCompactSliderView : UIView
@property (nonatomic, copy) NSString *specID;
@property (nonatomic, strong, readonly) UIImageView *iconView;
@property (nonatomic, strong, readonly) UILabel *titleLabel;
@property (nonatomic, strong, readonly) UIButton *valueButton;
@property (nonatomic, strong, readonly) UISlider *slider;
- (void)applyIconName:(NSString *)symbolName accentColor:(UIColor *)accentColor;
@end

SDCompactSliderView *SDCompactSliderViewInCell(UITableViewCell *cell);
void SDUpdateCompactSliderButton(SDCompactSliderView *sv, double val, NSString *unit, BOOL allowDecimal);
void SDCleanupCustomAmbientViews(UITableViewCell *cell);
