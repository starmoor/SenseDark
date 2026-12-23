#pragma once

#import <UIKit/UIKit.h>

CGFloat SDHeightForAmbientSpecifier(id specifier);
void SDConfigureAmbientCell(UITableViewCell *cell, id specifier);

NSArray *SDBuildAmbientSpecifiers(void);
void SDSetAmbientSpecifiersVisible(id controller, BOOL show, BOOL animated);
void SDRebuildAmbientPanelForLanguageChange(id controller);
void SDSyncResumeButtonRow(id controller, BOOL show, BOOL animated);
void SDSyncLowPowerIntervalRow(id controller, BOOL show, BOOL animated);

void SDHandleAmbientRowTap(id controller, UITableView *tv, NSIndexPath *ip, NSString *ident);
void SDSetRadioCellChecked(UITableViewCell *cell, BOOL checked);
void SDSyncRadioSelection(id controller, UITableView *tv, NSString *checkedID);
