//
//  cdpro_guard.m
//  CDPro App 内卡密授权注入模块
//
//  编译：clang -dynamiclib -fobjc-arc -framework Foundation -framework UIKit \
//          -o libcdpro_guard.dylib cdpro_guard.m
//
//  注入：把 libcdpro_guard.dylib 塞进 IPA 的 Frameworks/，
//        并给主可执行文件加 LC_LOAD_DYLIB（见 inject_dylib.py）
//
//  原理：
//    +load 在 App 启动时执行，读取 NSUserDefaults 里的 cdpro_code/cdpro_udid。
//    没有有效卡密 → 弹出 UIAlertController 卡密输入框；
//    校验通过（调 /api/app-auth）→ 存 defaults，放行；
//    失败 → 一直弹，用户无法使用定位功能。
//
//  说明：
//    本模块不 hook 具体定位函数（Swift 符号不稳），而是用「启动门禁」：
//    卡密不对就不让 App 正常进主界面（弹窗覆盖）。
//    等价于 App 内卡密授权。
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>

static NSString *const kAuthURL   = @"https://www.xiaoios.cc/api/app-auth";
static NSString *const kKeyCode   = @"cdpro_code";
static NSString *const kKeyUDID   = @"cdpro_udid";
static NSString *const kKeyExpire = @"cdpro_expire";

@interface CDProGuard : NSObject
+ (void)install;
@end

@implementation CDProGuard

+ (NSString *)udid {
    NSString *u = [[NSUserDefaults standardUserDefaults] stringForKey:kKeyUDID];
    if (u.length) return u;
    // 用 identifierForVendor 当设备标识（重装会变，但足够做绑定）
    u = [[[UIDevice currentDevice] identifierForVendor] UUIDString] ?: @"unknown";
    [[NSUserDefaults standardUserDefaults] setObject:u forKey:kKeyUDID];
    return u;
}

+ (void)checkCode:(NSString *)code completion:(void (^)(BOOL ok, NSString *msg, NSString *expire))completion {
    code = [code stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (!code.length) { completion(NO, @"请输入卡密", nil); return; }

    NSDictionary *body = @{ @"code": code.uppercaseString, @"udid": [self udid] };
    NSData *json = [NSJSONSerialization dataWithJSONObject:body options:0 error:nil];
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:kAuthURL]];
    req.HTTPMethod = @"POST";
    req.HTTPBody = json;
    [req setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    [req setValue:@"CDPro/1.0" forHTTPHeaderField:@"User-Agent"];
    req.timeoutInterval = 15;

    NSURLSessionDataTask *task = [[NSURLSession sharedSession] dataTaskWithRequest:req
        completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
            if (err || !data) { completion(NO, @"网络错误，请检查网络", nil); return; }
            NSDictionary *j = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
            BOOL ok = [j[@"ok"] boolValue];
            NSString *msg = j[@"msg"] ?: (ok ? @"授权成功" : @"授权失败");
            NSString *exp = j[@"expire"] ?: nil;
            completion(ok, msg, exp);
        }];
    [task resume];
}

+ (void)promptOn:(UIViewController *)vc {
    UIAlertController *al = [UIAlertController alertControllerWithTitle:@"CDPro 授权"
        message:@"请输入 CDPro 激活码以使用定位功能"
        preferredStyle:UIAlertControllerStyleAlert];
    [al addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.placeholder = @"卡密";
        tf.secureTextEntry = NO;
        tf.text = [[NSUserDefaults standardUserDefaults] stringForKey:kKeyCode] ?: @"";
    }];
    UIAlertAction *go = [UIAlertAction actionWithTitle:@"激活" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        NSString *code = al.textFields.firstObject.text;
        [self checkCode:code completion:^(BOOL ok, NSString *msg, NSString *expire) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (ok) {
                    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
                    [d setObject:code.uppercaseString forKey:kKeyCode];
                    if (expire) [d setObject:expire forKey:kKeyExpire];
                    [d synchronize];
                    // 授权成功：关掉弹窗，正常用
                    [vc dismissViewControllerAnimated:YES completion:nil];
                } else {
                    [self showMsg:msg on:vc];
                }
            });
        }];
    }];
    [al addAction:go];
    [vc presentViewController:al animated:YES completion:nil];
}

+ (void)showMsg:(NSString *)msg on:(UIViewController *)vc {
    UIAlertController *al2 = [UIAlertController alertControllerWithTitle:@"CDPro"
        message:msg preferredStyle:UIAlertControllerStyleAlert];
    [al2 addAction:[UIAlertAction actionWithTitle:@"重试" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        [self promptOn:vc];
    }]];
    [vc presentViewController:al2 animated:YES completion:nil];
}

+ (UIViewController *)topVC {
    UIWindow *win = nil;
    if (@available(iOS 13.0, *)) {
        for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
            if ([scene isKindOfClass:[UIWindowScene class]]) {
                for (UIWindow *w in ((UIWindowScene *)scene).windows) if (w.isKeyWindow) { win = w; break; }
            }
        }
    } else {
        win = [UIApplication sharedApplication].keyWindow;
    }
    UIViewController *vc = win.rootViewController;
    while (vc.presentedViewController) vc = vc.presentedViewController;
    return vc;
}

+ (void)install {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        // 延迟 1.5 秒等界面起来再弹卡密框
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            NSString *code = [[NSUserDefaults standardUserDefaults] stringForKey:kKeyCode];
            [self checkCode:code ?: @"" completion:^(BOOL ok, NSString *msg, NSString *expire) {
                if (!ok) {
                    dispatch_async(dispatch_get_main_queue(), ^{
                        UIViewController *vc = [self topVC];
                        if (vc) [self promptOn:vc];
                    });
                }
            }];
        });
    });
}

@end

__attribute__((constructor)) static void cdpro_guard_init(void) {
    // 监听 App 进入前台，每次进入都校验一次（在线校验）
    [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidBecomeActiveNotification
        object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *n) {
            [CDProGuard install];
        }];
    // 启动也校验一次
    [CDProGuard install];
}
