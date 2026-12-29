#import "SS16AppDelegate.h"
#import "SS16RootViewController.h"

@implementation SS16AppDelegate

- (BOOL)application:(UIApplication *)application didFinishLaunchingWithOptions:(NSDictionary *)launchOptions {
    self.window = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    self.window.rootViewController = [[UINavigationController alloc] initWithRootViewController:[[SS16RootViewController alloc] init]];
    [self.window makeKeyAndVisible];
    return YES;
}

@end
