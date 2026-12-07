// logoglow — pin the glowing Apple logo on PROLED MacBook Pros to any brightness,
// independent of the screen brightness and the ambient light sensor.
//
// How it works: corebrightnessd drives the logo LEDs ("bklb-backlight") through
// CoreBrightness's CBLEPWM* modules. At startup those modules read three
// curves from the com.apple.CoreBrightness defaults domain:
//
//   LEPWMBrightnessNitsMapping          screen nits -> logo nits
//   LEPWMLuxToMinNitsRestrictionMapping ambient lux -> logo floor
//   LEPWMLuxToMaxNitsRestrictionMapping ambient lux -> logo ceiling (180 nits in the dark!)
//
// Flatten all three to one value, restart the daemon, and the logo sits at that
// value no matter what the screen or the room is doing.

#import <Foundation/Foundation.h>
#import <objc/message.h>
#include <dlfcn.h>
#include <unistd.h>
#include <signal.h>
#include <sys/stat.h>
#include <time.h>

#define LOGOGLOW_VERSION "2"
static const char *kWatchdogPid = "/var/run/logoglow-lidawake.pid";
static void LidAwakeOff(void);

static NSString *const kDomain = @"com.apple.CoreBrightness";
static NSString *const kMode = @"LEBacklightMode";
static NSArray<NSString *> *TableKeys(void) {
    return @[ @"LEPWMBrightnessNitsMapping",
              @"LEPWMLuxToMinNitsRestrictionMapping",
              @"LEPWMLuxToMaxNitsRestrictionMapping" ];
}
static const double kMinNits = 12.5, kMaxNits = 1000.0;

static id BrightnessClient(void) {
    static id client;
    if (!client) {
        dlopen("/System/Library/PrivateFrameworks/CoreBrightness.framework/CoreBrightness", RTLD_NOW);
        Class c = NSClassFromString(@"BrightnessSystemClient");
        if (!c) { fprintf(stderr, "CoreBrightness not available on this Mac.\n"); exit(1); }
        client = [c new];
    }
    return client;
}

static NSDictionary *LogoState(void) {
    id r = ((id (*)(id, SEL, id))objc_msgSend)(BrightnessClient(), NSSelectorFromString(@"copyPropertyForKey:"), @"LEPWMState");
    return [r isKindOfClass:NSDictionary.class] ? r : nil;
}

static void RequireRoot(const char *cmd) {
    if (geteuid() != 0) {
        fprintf(stderr, "`%s` changes a system setting. Run it with sudo:\n  sudo logoglow %s\n", cmd, cmd);
        exit(1);
    }
}

static void RestartDaemon(void) {
    // launchd respawns it immediately; the screen doesn't flicker.
    int rc = system("/bin/launchctl kickstart -k system/com.apple.corebrightnessd >/dev/null 2>&1");
    if (rc != 0) system("/usr/bin/killall corebrightnessd >/dev/null 2>&1");
}

static NSUserDefaults *Defaults(void) {
    return [[NSUserDefaults alloc] initWithSuiteName:kDomain];
}

static double Num(NSDictionary *d, NSString *k) { return [d[k] doubleValue]; }

static void PrintStatus(void) {
    NSUserDefaults *u = Defaults();
    NSDictionary *s = LogoState();
    if (!s) {
        printf("No glowing logo found (this needs a MacBook Pro with the PROLED XDR display).\n");
        return;
    }
    id modeObj = [u objectForKey:kMode];
    long mode = modeObj ? [modeObj longValue] : 2;
    NSArray *pin = [u objectForKey:TableKeys()[2]];
    NSString *override = pin ? [NSString stringWithFormat:@"pinned at %.0f nits", [pin[0][1] doubleValue]] : @"none (Apple auto)";
    if (geteuid() != 0 && !pin) override = @"none (or run with sudo to read it)";

    double applied = Num(s, @"AppliedNits");
    int bar = (int)lround(applied / kMaxNits * 30);
    printf("logo     %s\n", mode == 0 ? "OFF" : "on");
    printf("override %s\n", override.UTF8String);
    printf("logo     %6.1f nits  [", applied);
    for (int i = 0; i < 30; i++) putchar(i < bar ? '#' : '.');
    printf("] %3.0f%%\n", applied / kMaxNits * 100);
    printf("screen   %6.1f nits\n", Num(s, @"DisplayNits"));
    printf("room     %6.1f lux\n", Num(s, @"Lux"));
    printf("limits   %.1f – %.1f nits\n", Num(s, @"MinNitsRestriction"), Num(s, @"MaxNitsRestriction"));
}

static void WaitForNits(double target) {
    for (int i = 0; i < 40; i++) {
        usleep(250 * 1000);
        NSDictionary *s = LogoState();
        if (s && fabs(Num(s, @"AppliedNits") - target) < 1.0) {
            printf("logo locked at %.0f nits\n", Num(s, @"AppliedNits"));
            return;
        }
    }
    NSDictionary *s = LogoState();
    printf("logo ramping, now at %.0f nits (target %.0f)\n", Num(s, @"AppliedNits"), target);
}

static void Pin(double nits, const char *cmd) {
    RequireRoot(cmd);
    if (nits < kMinNits) nits = kMinNits;
    if (nits > kMaxNits) nits = kMaxNits;
    NSArray *flat = @[ @[ @0, @(nits) ], @[ @1000000, @(nits) ] ];
    NSUserDefaults *u = Defaults();
    for (NSString *k in TableKeys()) [u setObject:flat forKey:k];
    [u removeObjectForKey:kMode]; // make sure it's not switched off
    [u synchronize];
    RestartDaemon();
    WaitForNits(nits);
}

static void Auto(void) {
    RequireRoot("auto");
    LidAwakeOff();
    NSUserDefaults *u = Defaults();
    for (NSString *k in TableKeys()) [u removeObjectForKey:k];
    [u removeObjectForKey:kMode];
    [u synchronize];
    RestartDaemon();
    printf("back to Apple's automatic logo brightness\n");
}

static void Off(void) {
    RequireRoot("off");
    NSUserDefaults *u = Defaults();
    [u setInteger:0 forKey:kMode];
    [u synchronize];
    printf("logo off\n");
}

// ---- lid-closed charge light: keep the Mac awake with the lid shut, safely ----
// `lidawake on <heartbeat>` sets `pmset disablesleep 1` and leaves a root watchdog that
// turns it back off as soon as the app stops touching <heartbeat> (90 s), or after 4 h.
// So a crashed or quit app can never leave the Mac unable to sleep in a bag.

static void SetDisableSleep(BOOL on) {
    system(on ? "/usr/bin/pmset -a disablesleep 1 >/dev/null 2>&1" : "/usr/bin/pmset -a disablesleep 0 >/dev/null 2>&1");
}

static void KillWatchdog(void) {
    FILE *f = fopen(kWatchdogPid, "r");
    if (!f) return;
    int pid = 0;
    if (fscanf(f, "%d", &pid) == 1 && pid > 1 && pid != getpid()) kill(pid, SIGTERM);
    fclose(f);
    unlink(kWatchdogPid);
}

static void LidAwakeOff(void) {
    KillWatchdog();
    SetDisableSleep(NO);
}

static void LidAwakeOn(const char *heartbeat) {
    KillWatchdog();
    SetDisableSleep(YES);
    pid_t pid = fork();
    if (pid != 0) return;              // parent returns; child becomes the watchdog
    setsid();
    pid = fork();
    if (pid != 0) _exit(0);
    freopen("/dev/null", "r", stdin); freopen("/dev/null", "w", stdout); freopen("/dev/null", "w", stderr);
    FILE *f = fopen(kWatchdogPid, "w");
    if (f) { fprintf(f, "%d\n", getpid()); fclose(f); }
    time_t started = time(NULL);
    for (;;) {
        sleep(15);
        struct stat st;
        BOOL fresh = stat(heartbeat, &st) == 0 && time(NULL) - st.st_mtime < 90;
        if (!fresh || time(NULL) - started > 4 * 3600) {
            SetDisableSleep(NO);
            unlink(kWatchdogPid);
            _exit(0);
        }
    }
}

static void Usage(void) {
    printf("logoglow — control the glowing Apple logo on PROLED MacBook Pros\n\n"
           "  logoglow                 show logo status\n"
           "  logoglow watch           live status\n"
           "  sudo logoglow max        pin the logo at full brightness (1000 nits)\n"
           "  sudo logoglow set <n>    pin the logo at n nits (12.5–1000) or n%% (e.g. 60%%)\n"
           "  sudo logoglow off        turn the logo off\n"
           "  sudo logoglow auto       undo everything, back to Apple's default\n"
           "  sudo logoglow lidawake on <file> | off\n"
           "                           (used by the app) keep the Mac awake with the lid closed\n"
           "                           while <file> is touched at least every 90 s, max 4 h\n");
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        NSString *cmd = argc > 1 ? @(argv[1]) : @"status";
        if ([cmd isEqual:@"status"]) PrintStatus();
        else if ([cmd isEqual:@"watch"]) {
            for (;;) { printf("\033[H\033[2J"); PrintStatus(); fflush(stdout); sleep(1); }
        }
        else if ([cmd isEqual:@"max"]) Pin(kMaxNits, "max");
        else if ([cmd isEqual:@"set"] && argc > 2) {
            NSString *v = @(argv[2]);
            double n = v.doubleValue;
            if ([v hasSuffix:@"%"]) n = kMaxNits * n / 100.0;
            if (n <= 0) { Usage(); return 1; }
            Pin(n, "set <n>");
        }
        else if ([cmd isEqual:@"off"]) Off();
        else if ([cmd isEqual:@"version"]) printf("%s\n", LOGOGLOW_VERSION);
        else if ([cmd isEqual:@"lidawake"] && argc > 2 && !strcmp(argv[2], "on") && argc > 3) { RequireRoot("lidawake"); LidAwakeOn(argv[3]); }
        else if ([cmd isEqual:@"lidawake"] && argc > 2 && !strcmp(argv[2], "off")) { RequireRoot("lidawake"); LidAwakeOff(); }
        else if ([cmd isEqual:@"on"] || [cmd isEqual:@"auto"]) Auto();
        else { Usage(); return [cmd isEqual:@"help"] || [cmd isEqual:@"-h"] ? 0 : 1; }
    }
    return 0;
}
