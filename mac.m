#import <Foundation/Foundation.h>
#import <AppKit/AppKit.h>
#include <CommonCrypto/CommonDigest.h>
#include <sys/mount.h>
#include <sys/stat.h>
#include <sys/file.h>
#include <sys/socket.h>
#include <sys/wait.h>
#include <spawn.h>
#include <poll.h>
#include <fcntl.h>
#include <unistd.h>
#include <dispatch/dispatch.h>
#include <time.h>
#include <errno.h>
#include <signal.h>
#include <dlfcn.h>
#include <dirent.h>

extern char **environ;

// Optional macOS services are looked up at runtime so mac.m keeps linking
// against Foundation alone (the app and the test dylibs need no extra flags).
@interface NSObject (PSDynamic)
- (id)sharedApplication;
- (id)dockTile;
- (void)setBadgeLabel:(NSString *)label;
- (id)currentNotificationCenter;
- (void)setDelegate:(id)delegate;
- (void)requestAuthorizationWithOptions:(NSUInteger)options
    completionHandler:(void (^)(BOOL granted, NSError *error))completionHandler;
- (id)requestWithIdentifier:(id)identifier content:(id)content trigger:(id)trigger;
- (void)addNotificationRequest:(id)request
    withCompletionHandler:(void (^)(NSError *error))completionHandler;
- (void)setTitle:(NSString *)title;
- (void)setBody:(NSString *)body;
@end

@interface PSNotifyDelegate : NSObject
@end
@implementation PSNotifyDelegate
- (void)userNotificationCenter:(id)center
    willPresentNotification:(id)notification
    withCompletionHandler:(void (^)(NSUInteger))completionHandler {
    if (completionHandler) completionHandler((1u << 2) | (1u << 1));
}
@end

static size_t put_text(char *out,size_t cap,const char *text) {
    if (!text || strlen(text)>=cap) return 0;
    return strlcpy(out,text,cap);
}
size_t ps_info(int what,char *out,size_t cap) {
    @autoreleasepool {
        if (what==0) return put_text(out,cap,NSBundle.mainBundle.bundlePath.UTF8String);
        time_t now=time(NULL);
        struct tm local;
        localtime_r(&now,&local);
        return strftime(out,cap,"%H:%M",&local);
    }
}

// ---------------------------------------------------------------------------
// Folder actions. Blood calls these synchronously from its UI event handler.
// Don't dispatch_sync back onto a potentially blocked UI thread. Reject nested
// calls while AppKit is running its tracking or modal event loop.
static BOOL ps_presenting;
static size_t ps_present(size_t (^show)(void)) {
    @autoreleasepool {
        if (!NSThread.isMainThread || ps_presenting || !NSClassFromString(@"NSApplication")) return 0;
        ps_presenting=YES;
        @try { return show(); }
        @finally { ps_presenting=NO; }
    }
}

#if __has_feature(objc_arc)
#define PS_AUTORELEASE(obj) (obj)
#else
#define PS_AUTORELEASE(obj) [(obj) autorelease]
#endif

static NSString *ps_dialog_text(const char *bytes,size_t len) {
    if (!bytes || !len || memchr(bytes,0,len)) return nil;
    return PS_AUTORELEASE([[NSString alloc] initWithBytes:bytes length:len encoding:NSUTF8StringEncoding]);
}

@interface PSMenuTarget : NSObject
@property NSInteger choice;
@end
@implementation PSMenuTarget
- (void)choose:(NSMenuItem *)item { self.choice=item.tag; }
@end

int ps_menu(int paused) {
    return (int)ps_present(^size_t{
        NSMenu *menu=PS_AUTORELEASE([[NSClassFromString(@"NSMenu") alloc] initWithTitle:@""]);
        PSMenuTarget *target=PS_AUTORELEASE([PSMenuTarget new]);
        NSArray *titles=@[@"Rename…",@"Edit Folders…",paused ? @"Resume Syncing" : @"Pause Syncing",
                          @"Remove from PSync…"];
        for (NSUInteger i=0;i<titles.count;i++) {
            if (i==3) [menu addItem:[NSClassFromString(@"NSMenuItem") separatorItem]];
            NSMenuItem *item=[menu addItemWithTitle:titles[i] action:@selector(choose:) keyEquivalent:@""];
            item.target=target;
            item.tag=i+1;
        }
        [menu popUpMenuPositioningItem:nil atLocation:[NSClassFromString(@"NSEvent") mouseLocation] inView:nil];
        return target.choice;
    });
}

static NSAlert *ps_alert(void) {
    NSAlert *alert=PS_AUTORELEASE([NSClassFromString(@"NSAlert") new]);
    // Use the bundled Fold icon even if the Dock icon changes during a sync.
    NSString *path=[NSBundle.mainBundle pathForResource:@"Fold" ofType:@"icns"];
    if (path) alert.icon=PS_AUTORELEASE([[NSClassFromString(@"NSImage") alloc] initWithContentsOfFile:path]);
    return alert;
}

int ps_confirm(int kind,const char *name,size_t n,const char *detail,size_t len) {
    return (int)ps_present(^size_t{
        NSString *folder=ps_dialog_text(name,n);
        NSString *paths=ps_dialog_text(detail,len);
        if (kind<0 || kind>2 || (kind!=1 && (!folder || !paths))) return 0;
        NSAlert *alert=ps_alert();
        NSString *action;
        if (kind==0) {
            alert.messageText=[NSString stringWithFormat:@"Remove “%@” from PSync?",folder];
            alert.informativeText=[NSString stringWithFormat:
                @"%@\n\nPSync will stop backing up this folder to all its destinations. "
                @"Your files and existing backups will stay where they are.",paths];
            action=@"Remove from PSync";
        } else if (kind==1) {
            alert.messageText=folder ? [NSString stringWithFormat:@"Stop syncing “%@”?",folder] : @"Stop syncing?";
            alert.informativeText=@"Completed copies will stay in place. PSync will remove the current "
                @"temporary copy if it can confirm ownership. Pause or quit to keep progress for later.";
            action=@"Stop Sync";
        } else {
            alert.messageText=[NSString stringWithFormat:@"Change destination for “%@”?",folder];
            alert.informativeText=[NSString stringWithFormat:
                @"%@\n\nExisting files will stay in place. Review the scan before approving the new destination.",paths];
            action=@"Change & Scan";
        }
        NSButton *cancel=[alert addButtonWithTitle:kind==1 ? @"Keep Syncing" : @"Cancel"];
        NSButton *confirm=[alert addButtonWithTitle:action];
        if (@available(macOS 11.0,*)) confirm.hasDestructiveAction=kind!=2;
        confirm.keyEquivalent=@"";
        cancel.keyEquivalent=@"\r";
        // AppKit can clear the default key equivalent during alert layout.
        // Keep Return, keypad Enter and Escape safe throughout the modal loop.
        Class events=NSClassFromString(@"NSEvent");
        id monitor=[events addLocalMonitorForEventsMatchingMask:NSEventMaskKeyDown handler:^NSEvent *(NSEvent *event) {
            if (event.window==alert.window && (event.keyCode==36 || event.keyCode==76 || event.keyCode==53)) {
                [cancel performClick:nil];
                return nil;
            }
            return event;
        }];
        @try { return [alert runModal]==NSAlertSecondButtonReturn; }
        @finally { if (monitor) [events removeMonitor:monitor]; }
    });
}

size_t ps_rename(const char *name,size_t n,char *out,size_t cap) {
    return ps_present(^size_t{
        NSString *folder=ps_dialog_text(name,n);
        if (!folder || !out || !cap) return 0;
        NSAlert *alert=ps_alert();
        alert.messageText=@"Rename folder";
        alert.informativeText=@"Only the name in PSync will change.";
        NSTextField *field=[NSClassFromString(@"NSTextField") textFieldWithString:folder];
        field.frame=NSMakeRect(0,0,260,24);
        field.usesSingleLineMode=YES;
        alert.accessoryView=field;
        [alert addButtonWithTitle:@"Save"];
        [alert addButtonWithTitle:@"Cancel"].keyEquivalent=@"\033";
        alert.window.initialFirstResponder=field;
        if ([alert runModal]!=NSAlertFirstButtonReturn) return 0;
        NSString *value=[field.stringValue stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if ([value rangeOfCharacterFromSet:NSCharacterSet.controlCharacterSet].location!=NSNotFound) return 0;
        // Blood consumes a byte slice and checks the required size before
        // reading it, so an oversized name can be reported separately.
        size_t needed=[value lengthOfBytesUsingEncoding:NSUTF8StringEncoding];
        if (needed && needed<=cap) memcpy(out,value.UTF8String,needed);
        return needed;
    });
}
#undef PS_AUTORELEASE

// ---------------------------------------------------------------------------
// Worker -> app progress channel
//
// ps_start gives the worker one end of a nonblocking AF_UNIX SOCK_DGRAM
// socketpair as stdout; the app keeps the other end. Datagrams carry the
// latest progress state, so a slow UI only ever drops stale updates and never
// blocks the worker. A paused or cancelled worker still services this socket
// (control datagrams come back on the same descriptor), and retains the
// stdin flock and parent-death watcher used by earlier versions.

#define PS_MSG_MAGIC    0x50535933u
#define PS_CTL_MAGIC    0x50534333u
#define PS_MSG_VERSION  2
#define PS_EXIT_CANCELLED 8

enum { PS_PHASE_SCAN=0, PS_PHASE_COPY=1, PS_PHASE_VERIFY=2 };
enum { PS_CTL_RESUME=0, PS_CTL_PAUSE=1, PS_CTL_CANCEL=2, PS_CTL_QUIT=3 };
static int discard_requested;
static uint64_t run_id;

typedef struct {
    uint32_t magic;
    uint16_t version;
    uint16_t flags;
    uint64_t plan_len,planned,position,completed,logical,failed;
    int32_t phase;
    uint32_t nlen;
    uint64_t done,total;
    uint64_t files_done,files_total,ordinal;
    uint64_t folder,target;
    char path[PATH_MAX];
} ps_pmsg;

typedef struct {
    uint32_t magic;
    int32_t cmd;
} ps_cmsg;

static uint64_t ps_now_ns(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC,&ts);
    return (uint64_t)ts.tv_sec*1000000000ull+(uint64_t)ts.tv_nsec;
}

static void ps_base_name(const char *p,size_t n,const char **base,size_t *len) {
    size_t start=0;
    for (size_t i=0;i<n;i++) if (p[i]=='/') start=i+1;
    *base=p+start;
    *len=n-start;
}

// Child-side state (only active inside a --worker process that called ps_parent).
static int child_fd=-1;
static pid_t child_parent=0;
static int child_paused=0,child_cancel=0,child_chan_dead=0;
static int child_phase=-1;
static uint64_t check_folder,check_target;
enum { PS_CHECK_PREFIX=1, PS_RESUMING=2 };
static uint16_t child_transfer=0;
static char child_path[PATH_MAX];
static size_t child_path_len=0;
static uint64_t child_done=0,child_total=0;
static uint64_t child_files_done=0,child_files_total=0;
static uint64_t child_copy_started=0,child_copy_done=0;
static char child_copy_name[PATH_MAX];
static size_t child_copy_name_len=0;
static int child_copy_counted=0;
static uint64_t child_verify_started=0;
static char child_verify_name[PATH_MAX];
static size_t child_verify_name_len=0;
static uint64_t child_last_send=0;
// A private, unlinked file carries the immutable queue and one outcome byte
// per transfer. Dropped progress datagrams cannot lose completed rows.
static FILE *activity_file;
static int share_plan;
static uint64_t plan_len,planned,position,completed,logical,failed,task_size,task_high;
static void child_send(void);
static void child_reset_stream(int phase);

static int write_activity(const char *data,size_t len,off_t offset) {
    while (len) {
        ssize_t n=pwrite(fileno(activity_file),data,len,offset);
        if (n<0 && errno==EINTR) continue;
        if (n<=0) return 0;
        offset+=n;
        data+=n;
        len-=n;
    }
    return 1;
}

void ps_publish(const char *data,size_t len,uint64_t bytes,uint64_t count) {
    if (child_fd<0) return;
    planned=bytes;
    child_files_total=count;
    activity_file=tmpfile();
    if (!activity_file || !write_activity(data,len,0)) return;
    plan_len=len;
    share_plan=1;
}

void ps_transfer(uint64_t index,uint64_t size) {
    if (child_fd<0) return;
    position=index+1;
    task_high=0;
    task_size=size;
    child_reset_stream(PS_PHASE_COPY);
    child_transfer=0;
    child_send();
}

void ps_delivered(int ok) {
    if (child_fd<0) return;
    char result=ok?1:2;
    if (plan_len && !write_activity(&result,1,plan_len+completed)) {
        plan_len=0;
        share_plan=0;
    }
    completed++;
    if (!ok) failed++;
    logical+=ok?task_size:task_high;
    task_size=task_high=0;
}

static void child_send(void) {
    if (child_fd<0 || child_chan_dead) return;
    ps_pmsg m;
    memset(&m,0,sizeof m);
    m.magic=PS_MSG_MAGIC;
    m.version=PS_MSG_VERSION;
    m.phase=child_phase;
    if (child_phase==PS_PHASE_SCAN) {
        m.folder=check_folder;
        m.target=check_target;
    }
    m.flags=child_phase==PS_PHASE_COPY ? child_transfer : 0;
    if (child_phase==PS_PHASE_COPY && child_transfer!=PS_CHECK_PREFIX)
        task_high=MAX(task_high,MIN(child_done,task_size));
    m.plan_len=plan_len;
    m.planned=planned;
    m.position=position;
    m.completed=completed;
    m.failed=failed;
    m.logical=logical+task_high;
    m.done=child_done;
    m.total=child_total;
    int explicit_counts=child_files_total>0 || child_files_done>0;
    m.files_done=explicit_counts ? child_files_done :
        (child_phase==PS_PHASE_COPY ? child_copy_done : 0);
    m.files_total=explicit_counts ? child_files_total : 0;
    m.ordinal=child_phase==PS_PHASE_VERIFY ? child_verify_started :
        (child_phase==PS_PHASE_COPY ? child_copy_started : 0);
    m.nlen=(uint32_t)child_path_len;
    if (child_path_len) memcpy(m.path,child_path,child_path_len);
    ssize_t r;
    if (share_plan) {
        union { struct cmsghdr align; char bytes[CMSG_SPACE(sizeof(int))]; } control={0};
        struct iovec vec={&m,sizeof m};
        struct msghdr msg={.msg_iov=&vec,.msg_iovlen=1,.msg_control=control.bytes,.msg_controllen=sizeof control.bytes};
        struct cmsghdr *c=CMSG_FIRSTHDR(&msg);
        c->cmsg_level=SOL_SOCKET; c->cmsg_type=SCM_RIGHTS; c->cmsg_len=CMSG_LEN(sizeof(int));
        int fd=fileno(activity_file);
        memcpy(CMSG_DATA(c),&fd,sizeof fd);
        do { r=sendmsg(child_fd,&msg,0); } while (r<0 && errno==EINTR);
        if (r==sizeof m) share_plan=0;
    } else {
        do { r=send(child_fd,&m,sizeof m,0); } while (r<0 && errno==EINTR);
    }
    child_last_send=ps_now_ns();
    if (r<0 && (errno==EPIPE || errno==ECONNRESET || errno==ENOTCONN)) child_chan_dead=1;
}

static void child_spin_controls(void) {
    if (child_fd<0) return;
    for (;;) {
        ps_cmsg c;
        ssize_t r=recv(child_fd,&c,sizeof c,0);
        if (r==(ssize_t)sizeof c && c.magic==PS_CTL_MAGIC) {
            if (c.cmd==PS_CTL_PAUSE) child_paused=1;
            else if (c.cmd==PS_CTL_RESUME) child_paused=0;
            else if (c.cmd==PS_CTL_CANCEL || c.cmd==PS_CTL_QUIT) {
                discard_requested=c.cmd==PS_CTL_CANCEL;
                child_cancel=1;
                child_paused=0;
            }
            continue;
        }
        if (r==0) { child_chan_dead=1; break; }
        if (r<0 && errno==EINTR) continue;
        break;
    }
}

// Returns 1 when cancelled. Blocks while paused, but keeps listening for
// resume, cancel and parent death so a paused worker can never wedge.
static int child_wait(void) {
    if (child_fd<0) return 0;
    for (;;) {
        child_spin_controls();
        if (child_cancel) return 1;
        if (!child_paused) return 0;
        if (child_parent>0 && getppid()!=child_parent) _exit(7);
        if (child_chan_dead) return 1;
        struct pollfd pfd;
        pfd.fd=child_fd;
        pfd.events=POLLIN;
        pfd.revents=0;
        int pr=poll(&pfd,1,100);
        if (pr<0 && errno!=EINTR) {
            struct timespec ts={0,20000000};
            nanosleep(&ts,NULL);
        }
    }
}

static void child_reset_stream(int phase) {
    child_phase=phase;
    child_path_len=0;
    child_path[0]=0;
    child_done=0;
    child_total=0;
    child_files_done=0;
    child_files_total=0;
}

// Include the root in every scan sample: intermediate datagrams can be dropped.
void ps_checking(uint64_t folder,uint64_t target) {
    if (child_fd<0) return;
    check_folder=folder;
    check_target=target;
    child_reset_stream(PS_PHASE_SCAN);
    child_send();
}

static void child_report(int phase,const char *path,size_t plen,
                         uint64_t done,uint64_t total,int force) {
    if (child_fd<0) return;
    if (phase!=child_phase) {
        child_reset_stream(phase);
        force=1;
    }
    if (plen>0) {
        if (plen>=PATH_MAX) plen=PATH_MAX-1;
        if (plen!=child_path_len || memcmp(child_path,path,plen)) {
            memcpy(child_path,path,plen);
            child_path[plen]=0;
            child_path_len=plen;
            force=1;
        }
        const char *base;
        size_t blen;
        ps_base_name(path,plen,&base,&blen);
        if (blen>0) {
            if (phase==PS_PHASE_COPY &&
                (blen!=child_copy_name_len || memcmp(child_copy_name,base,blen))) {
                if (blen>=PATH_MAX) blen=PATH_MAX-1;
                memcpy(child_copy_name,base,blen);
                child_copy_name_len=blen;
                child_copy_counted=0;
                child_copy_started++;
                force=1;
            } else if (phase==PS_PHASE_VERIFY &&
                (blen!=child_verify_name_len || memcmp(child_verify_name,base,blen))) {
                if (blen>=PATH_MAX) blen=PATH_MAX-1;
                memcpy(child_verify_name,base,blen);
                child_verify_name_len=blen;
                child_verify_started++;
                force=1;
            }
            if (phase==PS_PHASE_COPY && total>0 && done>=total && !child_copy_counted) {
                child_copy_counted=1;
                child_copy_done++;
                force=1;
            }
        }
        child_done=done;
        child_total=total;
        if (total>0 && done>=total) force=1;
    }
    if (!force && child_last_send && ps_now_ns()-child_last_send<50000000ull) return;
    child_send();
}

// Called by the engine (and by ps_copy/ps_hash internally). With a non-empty
// path, done/total are bytes for that path. With path==NULL, done/total are
// completed/total file counts for the current phase; total may be 0.
void ps_progress(int phase,const char *path,size_t n,uint64_t done,uint64_t total) {
    if (child_fd<0 || phase<0 || phase>PS_PHASE_VERIFY) return;
    if (!path) {
        if (phase!=child_phase) child_reset_stream(phase);
        child_files_done=done;
        child_files_total=total;
        // A completed file is no longer current during metadata-only checks.
        if (phase==PS_PHASE_SCAN) child_path_len=0;
        child_send();
        return;
    }
    char clean[PATH_MAX];
    size_t plen=0;
    size_t lim=n<PATH_MAX ? n : PATH_MAX-1;
    for (size_t i=0;i<lim && path[i];i++) clean[plen++]=path[i];
    if (plen==0) {
        if (phase!=child_phase) {
            child_reset_stream(phase);
            child_send();
        }
        return;
    }
    child_report(phase,clean,plen,done,total,0);
}

int ps_cancelled(void) {
    if (child_fd<0) return child_cancel;
    return child_wait();
}

static int child_wait_active(void) {
    return child_fd>=0 ? child_wait() : 0;
}

// ---------------------------------------------------------------------------
// Parent-side state and formatting

static NSTask *worker;
static int lock_fd = -1;
static int ipc_fd = -1;
static int worker_launched = 0;
static int run_cancelled = 0;
static int parent_paused = 0;

static int plan_fd=-1;
static ps_pmsg sample;
static uint64_t received_ns,rate_start,rate_bytes;

static void close_ipc(void) {
    if (plan_fd>=0) { close(plan_fd); plan_fd=-1; }
    if (ipc_fd>=0) { close(ipc_fd); ipc_fd=-1; }
}

static void reset_progress(void) {
    memset(&sample,0,sizeof sample);
    received_ns=ps_now_ns();
    rate_start=rate_bytes=0;
}

static void send_ctl(int cmd) {
    if (ipc_fd<0) return;
    ps_cmsg c={PS_CTL_MAGIC,cmd};
    ssize_t r;
    do { r=send(ipc_fd,&c,sizeof c,0); } while (r<0 && errno==EINTR);
}

static void parent_apply(const ps_pmsg *m,uint64_t now) {
    if (m->position && (!rate_start || now-received_ns>3000000000ull ||
        (sample.flags==PS_CHECK_PREFIX && m->flags!=PS_CHECK_PREFIX))) {
        rate_start=now;
        rate_bytes=m->logical;
    }
    received_ns=now;
    sample=*m;
}

static void ipc_drain(uint64_t now) {
    if (ipc_fd<0) return;
    ps_pmsg m,last;
    int got=0;
    for (;;) {
        union { struct cmsghdr align; char bytes[CMSG_SPACE(sizeof(int))]; } control={0};
        struct iovec vec={&m,sizeof m};
        struct msghdr msg={.msg_iov=&vec,.msg_iovlen=1,.msg_control=control.bytes,.msg_controllen=sizeof control.bytes};
        ssize_t r=recvmsg(ipc_fd,&msg,0);
        if (r<0) {
            if (errno==EINTR) continue;
            break;
        }
        if (r==0) break;
        struct cmsghdr *c=CMSG_FIRSTHDR(&msg);
        if (c && c->cmsg_level==SOL_SOCKET && c->cmsg_type==SCM_RIGHTS && c->cmsg_len==CMSG_LEN(sizeof(int))) {
            int fd;
            memcpy(&fd,CMSG_DATA(c),sizeof fd);
            if (plan_fd>=0) close(fd);
            else { plan_fd=fd; fcntl(fd,F_SETFD,FD_CLOEXEC); }
        }
        if (r==(ssize_t)sizeof m && m.magic==PS_MSG_MAGIC &&
            m.version==PS_MSG_VERSION && m.phase>=PS_PHASE_SCAN &&
            m.phase<=PS_PHASE_VERIFY && m.nlen<PATH_MAX) {
            last=m;
            got=1;
        }
    }
    if (got) parent_apply(&last,now);
}

static void format_bytes_pair(char *buf,size_t cap,uint64_t done,uint64_t total) {
    static const char *units[]={"B","KB","MB","GB","TB"};
    double t=(double)total;
    int u=0;
    while (t>=1000.0 && u<4) { t/=1000.0; u++; }
    double d=(double)done;
    for (int i=0;i<u;i++) d/=1000.0;
    if (u==0) snprintf(buf,cap,"%llu of %llu B",(unsigned long long)done,(unsigned long long)total);
    else if (t>=100.0) snprintf(buf,cap,"%.0f of %.0f %s",d,t,units[u]);
    else snprintf(buf,cap,"%.1f of %.1f %s",d,t,units[u]);
}

static void format_rate(char *buf,size_t cap,double rate) {
    static const char *units[]={"B/s","KB/s","MB/s","GB/s"};
    double v=rate;
    int u=0;
    while (v>=999.5 && u<3) { v/=1000.0; u++; }
    if (u==0) snprintf(buf,cap,"%.0f B/s",v);
    else if (v>=10.0) snprintf(buf,cap,"%.0f %s",v,units[u]);
    else snprintf(buf,cap,"%.1f %s",v,units[u]);
}

static void format_eta(char *buf,size_t cap,double secs) {
    if (secs<1.0) snprintf(buf,cap,"<1s left");
    else if (secs<60.0) snprintf(buf,cap,"%.0fs left",secs);
    else if (secs<3600.0) {
        int m=(int)(secs/60.0);
        int s=(int)(secs-m*60.0);
        snprintf(buf,cap,"%dm %02ds left",m,s);
    } else {
        int h=(int)(secs/3600.0);
        int m=(int)((secs-h*3600.0)/60.0);
        snprintf(buf,cap,"%dh %02dm left",h,m);
    }
}

static size_t display_name(const char *path,size_t plen,char *out,size_t cap) {
    if (!plen || cap<5) return 0;
    const char *base;
    size_t blen;
    ps_base_name(path,plen,&base,&blen);
    if (!blen) return 0;
    size_t take=blen>72 ? 72 : blen;
    if (take>cap-4) take=cap-4;
    while (take>0 && take<blen && (((unsigned char)base[take]&0xC0)==0x80)) take--;
    size_t o=0;
    for (size_t i=0;i<take;i++) {
        unsigned char c=(unsigned char)base[i];
        if (c<0x20 || c==0x7f) c='?';
        out[o++]=(char)c;
    }
    if (take<blen) { out[o++]='.'; out[o++]='.'; out[o++]='.'; }
    out[o]=0;
    return o;
}

// ---------------------------------------------------------------------------
// Worker lifecycle

static NSString *configuration_id(const char *json,size_t n) {
    if (!json || !n || n>UINT32_MAX) return nil;
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    if (!CC_SHA256(json,(CC_LONG)n,digest)) return nil;
    return [[NSData dataWithBytes:digest length:sizeof digest] base64EncodedStringWithOptions:0];
}

int ps_expected(const char *json,size_t n,const char *expected,size_t len) {
    @autoreleasepool {
        NSString *value=configuration_id(json,n);
        return value && value.length==len && !memcmp(value.UTF8String,expected,len);
    }
}

int ps_start(int mode,const char *json,size_t n) {
    @autoreleasepool {
        NSString *expected=configuration_id(json,n);
        if (!expected) return 0;
        if (worker.running) return 0;
        close_ipc();
        reset_progress();
        run_cancelled=0;
        parent_paused=0;
        int sv[2];
        if (socketpair(AF_UNIX,SOCK_DGRAM,0,sv)) return 0;
        int bufsize=65536;
        setsockopt(sv[0],SOL_SOCKET,SO_RCVBUF,&bufsize,sizeof bufsize);
        setsockopt(sv[1],SOL_SOCKET,SO_SNDBUF,&bufsize,sizeof bufsize);
        fcntl(sv[0],F_SETFL,fcntl(sv[0],F_GETFL,0)|O_NONBLOCK);
        fcntl(sv[0],F_SETNOSIGPIPE,1);
        fcntl(sv[1],F_SETNOSIGPIPE,1);
        fcntl(sv[0],F_SETFD,FD_CLOEXEC);
        fcntl(sv[1],F_SETFD,FD_CLOEXEC);
#if !__has_feature(objc_arc)
        [worker release];
#endif
        worker = [[NSTask alloc] init];
        worker.executableURL = NSBundle.mainBundle.executableURL;
        // NSTask duplicates this open file description onto stdin. The flock
        // survives either process dying until the last descriptor closes.
        worker.standardInput = [[NSFileHandle alloc] initWithFileDescriptor:lock_fd closeOnDealloc:NO];
        // The child end of the socketpair becomes the worker's stdout.
        worker.standardOutput = [[NSFileHandle alloc] initWithFileDescriptor:sv[1] closeOnDealloc:NO];
        worker.arguments = @[ @"--worker", @(mode).stringValue, @(getpid()).stringValue, expected ];
        arc4random_buf(&run_id,sizeof run_id);
        NSMutableDictionary *env=[NSMutableDictionary dictionaryWithDictionary:NSProcessInfo.processInfo.environment];
        env[@"PSYNC_TRANSFER_RUN"]=@(run_id).stringValue;
        worker.environment=env;
        worker.qualityOfService = NSQualityOfServiceUtility;
        NSError *error = nil;
        BOOL ok = [worker launchAndReturnError:&error];
        close(sv[1]);
        if (!ok) {
            close(sv[0]);
#if !__has_feature(objc_arc)
            [worker release];
#endif
            worker = nil;
            worker_launched = 0;
            return 0;
        }
        ipc_fd = sv[0];
        worker_launched = 1;
        return 1;
    }
}

// 1 running, 0 finished, -1 failed, -2 cancelled.
int ps_status(void) {
    if (worker.running) return 1;
    if (!worker_launched) {
        close_ipc();
        return -1;
    }
    int status;
    if (run_cancelled) status = -2;
    else {
        int term = worker.terminationStatus;
        status = term==0 ? 0 : (term==PS_EXIT_CANCELLED ? -2 : -1);
    }
    close_ipc();
    return status;
}

// Ask the worker to stop at its next checkpoint. Wait briefly so staged
// partial files can be removed, then fall back to signals if it is stuck.
static void stop_worker(int command) {
    if (worker.running) {
        run_cancelled = 1;
        send_ctl(command);
        for (int i=0;i<75 && worker.running;i++) usleep(20000);
        if (worker.running) {
            [worker terminate];
            for (int i=0;i<50 && worker.running;i++) usleep(20000);
        }
        if (worker.running) {
            pid_t pid = worker.processIdentifier;
            if (pid>1) kill(pid,SIGKILL);
            [worker waitUntilExit];
        }
    }
    parent_paused = 0;
    close_ipc();
}

void ps_stop(void) { stop_worker(PS_CTL_QUIT); }

void ps_pause(int paused) {
    paused = paused ? 1 : 0;
    if (!worker || !worker.running || ipc_fd<0) return;
    if (paused==parent_paused) return;
    parent_paused = paused;
    rate_start=0;
    received_ns=ps_now_ns();
    send_ctl(paused ? PS_CTL_PAUSE : PS_CTL_RESUME);
}

size_t ps_read_plan(uint64_t offset,char *out,size_t cap) {
    if (plan_fd<0 || !cap) return 0;
    ssize_t n=pread(plan_fd,out,cap,offset);
    return n>0?(size_t)n:0;
}

int ps_reduce_motion(void) {
    @autoreleasepool {
        NSWorkspace *ws=[NSClassFromString(@"NSWorkspace") sharedWorkspace];
        return ws.accessibilityDisplayShouldReduceMotion;
    }
}

static size_t format_sample(char *out,size_t cap,uint64_t now) {
    @autoreleasepool {
        ps_pmsg *m=&sample;
        char rate[80]="",eta[80]="",pair[96]="",name[128]="";
        int stalled=!parent_paused && now-received_ns>=10000000000ull;
        if (m->planned) format_bytes_pair(pair,sizeof pair,m->logical,m->planned);
        if (m->phase==PS_PHASE_SCAN) display_name(m->path,m->nlen,name,sizeof name);
        if (!parent_paused && rate_start && now-rate_start>=1500000000ull &&
            now-received_ns<2000000000ull && !m->failed && m->logical>rate_bytes &&
            m->logical<m->planned && m->flags!=PS_CHECK_PREFIX) {
            double speed=(double)(m->logical-rate_bytes)*1e9/(now-rate_start);
            format_rate(rate,sizeof rate,speed);
            double secs=(m->planned-m->logical)/speed;
            if (secs<86400) format_eta(eta,sizeof eta,secs);
        }
        NSDictionary *data=@{@"phase":@(m->phase),@"flags":@(m->flags),
            @"folder":@(m->folder),@"target":@(m->target),@"checked":@(m->files_done),
            @"length":@(plan_fd<0?0:m->plan_len),@"planned":@(m->planned),
            @"done":@(m->logical),@"position":@(m->position),@"completed":@(m->completed),
            @"failed":@(m->failed),@"stalled":stalled ? @YES : @NO,
            @"amount":@(pair),@"speed":@(rate),@"eta":@(eta),@"file":@(name)};
        NSData *json=[NSJSONSerialization dataWithJSONObject:data options:0 error:nil];
        if (!json || json.length>cap) return 0;
        memcpy(out,json.bytes,json.length);
        return json.length;
    }
}

size_t ps_poll(char *out,size_t cap) {
    if (!out || !cap || !worker_launched || !worker.running) return 0;
    uint64_t now=ps_now_ns();
    ipc_drain(now);
    return format_sample(out,cap,now);
}

static void parent_gone(void *unused) { (void)unused; _exit(7); }
int ps_parent(void) {
    const char *token=getenv("PSYNC_TRANSFER_RUN");
    if (token) run_id=strtoull(token,NULL,10);
    pid_t parent=getppid();
    if (parent<=1 || flock(STDIN_FILENO,LOCK_EX|LOCK_NB)) return -1;
    int type=0;
    socklen_t tl=sizeof type;
    if (!getsockopt(STDOUT_FILENO,SOL_SOCKET,SO_TYPE,&type,&tl) && type==SOCK_DGRAM) {
        int flags=fcntl(STDOUT_FILENO,F_GETFL,0);
        if (flags>=0) fcntl(STDOUT_FILENO,F_SETFL,flags|O_NONBLOCK);
        fcntl(STDOUT_FILENO,F_SETNOSIGPIPE,1);
        child_fd=STDOUT_FILENO;
        child_parent=parent;
    }
    dispatch_source_t watcher=dispatch_source_create(DISPATCH_SOURCE_TYPE_PROC,
        parent,DISPATCH_PROC_EXIT,dispatch_get_global_queue(QOS_CLASS_UTILITY,0));
    if (!watcher) return -1;
    dispatch_source_set_event_handler_f(watcher,parent_gone);
    dispatch_resume(watcher);
    if (getppid()!=parent) return -1;
    return parent;
}

// ---------------------------------------------------------------------------
// Dock badge, Finder reveal and optional notifications

void ps_badge(int count) {
    @autoreleasepool {
        NSString *label = count>0 ? [NSString stringWithFormat:@"%d",count] : nil;
        void (^apply)(void) = ^{
            Class appClass = NSClassFromString(@"NSApplication");
            if (!appClass) return;
            id app = [(id)appClass sharedApplication];
            if (!app) return;
            id tile = [app dockTile];
            if (tile) [tile setBadgeLabel:label];
        };
        if ([NSThread isMainThread]) apply();
        else dispatch_async(dispatch_get_main_queue(),apply);
    }
}

static id ps_notify_delegate=nil;
static int ps_notify_loaded=0;

void ps_notify(const char *text,size_t n) {
    @autoreleasepool {
        if (!text || !n) return;
        // UNUserNotificationCenter requires a real app bundle; skip in tests/tools.
        if (!NSBundle.mainBundle.bundleIdentifier) return;
        size_t len=0;
        while (len<n && text[len]) len++;
        if (!len) return;
        if (len>1000) len=1000;
        NSString *body=[[NSString alloc] initWithBytes:text length:len encoding:NSUTF8StringEncoding];
        if (!body) body=[[NSString alloc] initWithBytes:text length:len encoding:NSISOLatin1StringEncoding];
#if !__has_feature(objc_arc)
        [body autorelease];
#endif
        if (!body.length) return;
        if (!ps_notify_loaded) {
            dlopen("/System/Library/Frameworks/UserNotifications.framework/UserNotifications",RTLD_LAZY|RTLD_LOCAL);
            ps_notify_loaded=1;
        }
        Class centerClass=NSClassFromString(@"UNUserNotificationCenter");
        Class contentClass=NSClassFromString(@"UNMutableNotificationContent");
        Class requestClass=NSClassFromString(@"UNNotificationRequest");
        if (!centerClass || !contentClass || !requestClass) return;
        id center=[(id)centerClass currentNotificationCenter];
        if (!center) return;
        if (!ps_notify_delegate) ps_notify_delegate=[[PSNotifyDelegate alloc] init];
        [center setDelegate:ps_notify_delegate];
        void (^handler)(BOOL,NSError *)=^(BOOL granted,NSError *error) {
            (void)error;
            if (!granted) return;
            @autoreleasepool {
                id content=[[(id)contentClass alloc] init];
                [content setTitle:@"PSync"];
                [content setBody:body];
                NSString *ident=[[NSUUID UUID] UUIDString];
                id request=[(id)requestClass requestWithIdentifier:ident content:content trigger:nil];
                if (request) [center addNotificationRequest:request withCompletionHandler:nil];
#if !__has_feature(objc_arc)
                [content release];
#endif
            }
        };
        NSUInteger opts=(1u<<2)|(1u<<1)|(1u<<0); // alert, sound, badge
        [center requestAuthorizationWithOptions:opts completionHandler:handler];
    }
}

// Always address Finder explicitly. Reveal packages as items: opening a
// package through its default handler can execute an application.
int ps_open(const char *path,size_t n) {
    if (!path || !n || n>=PATH_MAX || memchr(path,0,n)) return 0;
    char file[PATH_MAX];
    memcpy(file,path,n);
    file[n]=0;
    if (file[0]!='/') return 0;
    struct stat st;
    if (lstat(file,&st)) return 0;
    int isdir=S_ISDIR(st.st_mode);
    if (!isdir && !S_ISREG(st.st_mode)) return 0;
    int reveal=!isdir;
    if (isdir) {
        @autoreleasepool {
            NSURL *url=[NSURL fileURLWithFileSystemRepresentation:file isDirectory:YES relativeToURL:nil];
            NSNumber *package=nil;
            reveal=!url || [url.pathExtension.lowercaseString isEqualToString:@"app"] ||
                ![url getResourceValue:&package forKey:NSURLIsPackageKey error:nil] ||
                !package || package.boolValue;
        }
    }
    const char *argv[6];
    int argc=0;
    argv[argc++]="/usr/bin/open";
    if (reveal) argv[argc++]="-R";
    else {
        argv[argc++]="-b";
        argv[argc++]="com.apple.finder";
    }
    argv[argc++]=file;
    argv[argc]=NULL;
    posix_spawn_file_actions_t actions;
    if (posix_spawn_file_actions_init(&actions)) return 0;
    posix_spawn_file_actions_addopen(&actions,STDOUT_FILENO,"/dev/null",O_WRONLY,0);
    posix_spawn_file_actions_addopen(&actions,STDERR_FILENO,"/dev/null",O_WRONLY,0);
    posix_spawnattr_t attr;
    int have_attr=!posix_spawnattr_init(&attr);
#ifdef POSIX_SPAWN_CLOEXEC_DEFAULT
    if (have_attr) posix_spawnattr_setflags(&attr,POSIX_SPAWN_CLOEXEC_DEFAULT);
#endif
    pid_t pid=0;
    int rc=posix_spawn(&pid,"/usr/bin/open",&actions,have_attr ? &attr : NULL,
                       (char *const *)argv,environ);
    if (have_attr) posix_spawnattr_destroy(&attr);
    posix_spawn_file_actions_destroy(&actions);
    if (rc || pid<=0) return 0;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY,0),^{
        int st=0;
        waitpid(pid,&st,0);
    });
    return 1;
}

// ---------------------------------------------------------------------------
// Filesystem helpers

// Only the explicit stdin duplicate survives exec.
int ps_lock(const char *p,size_t n) {
    if (!n || n>=PATH_MAX || memchr(p,0,n)) return 0;
    char file[PATH_MAX];
    memcpy(file,p,n);
    file[n]=0;
    int fd=open(file,O_CREAT|O_RDWR|O_NOFOLLOW|O_CLOEXEC,0600);
    if (fd<0) return 0;
    if (flock(fd,LOCK_EX|LOCK_NB)) { close(fd); return 0; }
    lock_fd=fd;
    return 1;
}

// Include the canonical root so redirected mounts and symlinks cannot silently
// substitute a different folder. Exclude SMB credentials from saved identities.
static int root_id(int fd,const char *p, size_t n, unsigned char *out, size_t cap) {
    @autoreleasepool {
        if (!n || memchr(p,0,n)) return 0;
        NSString *path = [[NSString alloc] initWithBytes:p length:n encoding:NSUTF8StringEncoding];
#if !__has_feature(objc_arc)
        [path autorelease];
#endif
        if (!path) return 0;
        NSURL *url = [NSURL fileURLWithPath:path isDirectory:YES];
        struct statfs fs;
        struct stat st,now;
        if (fstat(fd,&st) || !S_ISDIR(st.st_mode) || !st.st_ino ||
            lstat(path.fileSystemRepresentation,&now) || now.st_dev!=st.st_dev ||
            now.st_ino!=st.st_ino || fstatfs(fd,&fs)) return 0;
        NSString *id = nil;
        if (fs.f_flags & MNT_LOCAL) {
            if (![url getResourceValue:&id forKey:NSURLVolumeUUIDStringKey error:nil]) return 0;
        } else if (!strcmp(fs.f_fstypename,"smbfs")) {
            NSString *from = @(fs.f_mntfromname);
            id = [from componentsSeparatedByString:@"@"].lastObject;
        }
        if (!id.length || cap < 32) return 0;
        NSString *key = [NSString stringWithFormat:@"%@:%llu:%lld:%ld:%@",id,
            (unsigned long long)st.st_ino,(long long)st.st_birthtimespec.tv_sec,
            st.st_birthtimespec.tv_nsec,url.URLByResolvingSymlinksInPath.path];
        CC_SHA256(key.UTF8String,(CC_LONG)strlen(key.UTF8String),out);
        return 1;
    }
}

static void checkpoint(int fd,off_t size,const CC_SHA256_CTX *ctx);
static void confirm_checkpoint(int fd,off_t size);

// Resume only after comparing the entire staged prefix. Hash the complete
// source in the same pass, then independently re-read the completed stage.
static int digest(int fd, int dest, unsigned char *out,int phase,
                  const char *rel,size_t reln,off_t prefix) {
    struct stat a,b;
    if (fstat(fd,&a) || !S_ISREG(a.st_mode)) return 0;
    if (child_wait_active()) return -1;
    CC_SHA256_CTX ctx;
    CC_SHA256_Init(&ctx);
    unsigned char buf[131072],prior[131072];
    ssize_t n;
    uint64_t total=a.st_size>0 ? (uint64_t)a.st_size : 0;
    uint64_t done=0;
    if (prefix<0 || prefix>a.st_size) return -2;
    child_transfer=prefix ? PS_CHECK_PREFIX : 0;
    if (rel && reln) child_report(phase,rel,reln,0,total,1);
    while ((n=read(fd,buf,sizeof buf))>0) {
        if (child_wait_active()) return -1;
        CC_SHA256_Update(&ctx,buf,(CC_LONG)n);
        ssize_t skip=0;
        if (done<(uint64_t)prefix) {
            skip=MIN((uint64_t)n,(uint64_t)prefix-done);
            if (pread(dest,prior,skip,done)!=skip || memcmp(buf,prior,skip)) return -2;
        }
        if (dest>=0 && skip<n) {
            checkpoint(dest,done+n,&ctx);
            if (write(dest,buf+skip,n-skip)!=n-skip) return 0;
            confirm_checkpoint(dest,done+n);
        } else if (dest>=0 && done+n==(uint64_t)prefix && prefix==a.st_size) {
            checkpoint(dest,prefix,&ctx);
        }
        done+=(uint64_t)n;
        if (prefix && done>=(uint64_t)prefix) child_transfer=PS_RESUMING;
        if (rel && reln) child_report(phase,rel,reln,done,total,total>0 && done>=total);
    }
    if (n<0) return 0;
    if (child_wait_active()) return -1;
    CC_SHA256_Final(out,&ctx);
    return !fstat(fd,&b) && a.st_size==b.st_size &&
        !memcmp(&a.st_ctimespec,&b.st_ctimespec,sizeof a.st_ctimespec) &&
        !memcmp(&a.st_mtimespec,&b.st_mtimespec,sizeof a.st_mtimespec);
}

static int pathbuf(char *buf, const char *s, size_t n) {
    if (!n || n>=PATH_MAX || memchr(s,0,n)) return 0;
    memcpy(buf,s,n);
    buf[n]=0;
    return 1;
}
int ps_identity(const char *p,size_t n,unsigned char *out,size_t cap) {
    char file[PATH_MAX];
    if (!pathbuf(file,p,n)) return 0;
    int fd=open(file,O_DIRECTORY|O_NOFOLLOW_ANY);
    if (fd<0) return 0;
    int ok=root_id(fd,p,n,out,cap);
    close(fd);
    return ok;
}
size_t ps_volume(const char *p,size_t n,char *out,size_t cap,
                 uint64_t *total,uint64_t *available,int *kind) {
    char file[PATH_MAX];
    struct statfs fs;
    if (!pathbuf(file,p,n) || statfs(file,&fs)) return 0;
    *total=fs.f_blocks*fs.f_bsize;
    *available=fs.f_bavail*fs.f_bsize;
    if (!(fs.f_flags&MNT_LOCAL)) *kind=2;
    else if (!strncmp(fs.f_mntonname,"/Volumes/",9))
        *kind=!strcmp(fs.f_fstypename,"exfat") ? 3 : 1;
    else *kind=0;
    return put_text(out,cap,*kind ? fs.f_mntonname : "/");
}
int ps_hash(const char *p,size_t n,unsigned char *out,size_t cap) {
    char file[PATH_MAX];
    if (cap<32 || !pathbuf(file,p,n)) return 0;
    if (child_wait_active()) return 0;
    int fd=open(file,O_RDONLY|O_NOFOLLOW_ANY|O_NONBLOCK);
    if (fd<0) return 0;
    // ps_hash is used both while scanning and to verify a freshly copied file.
    int phase=child_phase==PS_PHASE_VERIFY ? PS_PHASE_VERIFY : PS_PHASE_SCAN;
    int ok=digest(fd,-1,out,phase,file,strlen(file),0)==1;
    close(fd);
    return ok;
}

// One worker, one inventory generation. Records are sorted by a fingerprint
// of root identity, exact path and stat metadata. No filenames in the index.
typedef struct {
    unsigned char key[32],hash[32];
} IndexRow;
typedef struct {
    uint64_t version,count;
    int64_t baseline;
    unsigned char mapping[32],checksum[32];
} IndexHead;
static struct {
    int dir;
    IndexHead head;
    IndexRow *old,*next;
    size_t used,capacity;
} inventory_state={.dir=-1};

static int compare_index(const void *a,const void *b) {
    return memcmp(a,b,32);
}
static void index_digest(const IndexHead *h,const IndexRow *rows,unsigned char out[32]) {
    CC_SHA256_CTX ctx;
    CC_SHA256_Init(&ctx);
    CC_SHA256_Update(&ctx,h,offsetof(IndexHead,checksum));
    CC_SHA256_Update(&ctx,rows,(CC_LONG)(h->count*sizeof(IndexRow)));
    CC_SHA256_Final(out,&ctx);
}
static int read_all(int fd,void *data,size_t size) {
    unsigned char *bytes=data;
    while (size) {
        ssize_t n=read(fd,bytes,size);
        if (n<=0) return 0;
        bytes+=n;
        size-=n;
    }
    return 1;
}
void ps_index_begin(const char *dir,size_t n,const char *mapping,size_t len,int mode) {
    char path[PATH_MAX];
    if (!pathbuf(path,dir,n) || len>UINT32_MAX) return;
    int base=open(path,O_DIRECTORY|O_NOFOLLOW_ANY|O_CLOEXEC);
    if (base<0) return;
    // Consume the previous generation before starting. A killed worker will
    // leave no reusable snapshot. Explicit checks always build from scratch.
    int fd=openat(base,"inventory.bin",O_RDONLY|O_NOFOLLOW|O_NONBLOCK);
    if (fd>=0 && unlinkat(base,"inventory.bin",0)) { close(fd); close(base); return; }
    if (!mode) { if (fd>=0) close(fd); close(base); return; }
    inventory_state.dir=base;
    IndexHead *head=&inventory_state.head;
    head->version=1;
    head->baseline=time(NULL);
    CC_SHA256(mapping,(CC_LONG)len,head->mapping);
    if (fd<0) return;
    IndexHead h;
    struct stat st;
    if (mode==1 && !fstat(fd,&st) && S_ISREG(st.st_mode) && st.st_uid==geteuid() &&
        read_all(fd,&h,sizeof h) && h.version==head->version &&
        h.count>0 && h.count<=1000000 && st.st_size==sizeof h+h.count*sizeof(IndexRow) &&
        !memcmp(h.mapping,head->mapping,32) && h.baseline>0 &&
        h.baseline<=head->baseline && head->baseline-h.baseline<86400) {
        IndexRow *rows=malloc(h.count*sizeof *rows);
        if (rows && read_all(fd,rows,h.count*sizeof *rows)) {
            unsigned char sum[32];
            index_digest(&h,rows,sum);
            if (!memcmp(sum,h.checksum,32)) {
                inventory_state.old=rows;
                *head=h;
                rows=NULL;
            }
        }
        free(rows);
    }
    close(fd);
}
void ps_index_end(int complete) {
    int base=inventory_state.dir;
    if (base<0) return;
    if (complete && inventory_state.used) {
        IndexHead h=inventory_state.head;
        h.count=inventory_state.used;
        IndexRow *rows=inventory_state.next;
        qsort(rows,h.count,sizeof *rows,compare_index);
        index_digest(&h,rows,h.checksum);
        // Exclusive create and a checksum over header + rows make torn writes
        // unusable. No temporary inventory files remain after a crash.
        int fd=openat(base,"inventory.bin",O_CREAT|O_EXCL|O_WRONLY|O_NOFOLLOW,0600);
        if (fd>=0) {
            size_t size=h.count*sizeof *rows;
            if (write(fd,&h,sizeof h)!=sizeof h || write(fd,rows,size)!=(ssize_t)size || fsync(fd))
                unlinkat(base,"inventory.bin",0);
            close(fd);
        }
    }
    free(inventory_state.old);
    free(inventory_state.next);
    close(base);
    memset(&inventory_state,0,sizeof inventory_state);
    inventory_state.dir=-1;
}

static void index_key(IndexRow *row,const char *path,size_t n,const char *root,struct stat st) {
    CC_SHA256_CTX ctx;
    CC_SHA256_Init(&ctx);
    CC_SHA256_Update(&ctx,root,64);
    CC_SHA256_Update(&ctx,path,(CC_LONG)n);
    int64_t fields[]={st.st_dev,st.st_ino,st.st_size,st.st_mode,st.st_gen,
        st.st_birthtimespec.tv_sec,st.st_birthtimespec.tv_nsec,
        st.st_mtimespec.tv_sec,st.st_mtimespec.tv_nsec,
        st.st_ctimespec.tv_sec,st.st_ctimespec.tv_nsec};
    CC_SHA256_Update(&ctx,fields,sizeof fields);
    CC_SHA256_Final(row->key,&ctx);
}

// Return 2 for a historical digest. A hit is never evidence of fresh verification.
int ps_index_hash(const char *p,size_t n,const char *root,size_t rn,
                  unsigned char *out,size_t cap,int fresh) {
    if (inventory_state.dir<0) return ps_hash(p,n,out,cap);
    char path[PATH_MAX];
    if (cap<32 || !pathbuf(path,p,n) || rn!=64 || child_wait_active()) return 0;
    struct stat st;
    IndexRow row;
    IndexRow *prior=NULL;
    // Avoid an extra SMB open/close on cache hits. Any unsupported no-follow
    // lookup or cache miss falls through to a full read with an fd-bound key.
    if (!fresh && inventory_state.old && !fstatat(AT_FDCWD,path,&st,AT_SYMLINK_NOFOLLOW_ANY) &&
        S_ISREG(st.st_mode) && st.st_ino && st.st_birthtimespec.tv_sec) {
        index_key(&row,path,n,root,st);
        prior=bsearch(&row,inventory_state.old,inventory_state.head.count,sizeof row,compare_index);
    }
    if (prior) memcpy(row.hash,prior->hash,32);
    else {
        int fd=open(path,O_RDONLY|O_NONBLOCK|O_NOFOLLOW_ANY);
        if (fd<0) return 0;
        if (fstat(fd,&st) || !S_ISREG(st.st_mode)) { close(fd); return 0; }
        index_key(&row,path,n,root,st);
        int ok=digest(fd,-1,row.hash,fresh?PS_PHASE_VERIFY:PS_PHASE_SCAN,path,n,0);
        close(fd);
        if (ok!=1) return 0;
    }
    memcpy(out,row.hash,32);
    if (inventory_state.used==inventory_state.capacity && inventory_state.used<1000000) {
        size_t count=inventory_state.capacity?MIN(1000000,inventory_state.capacity*2):256;
        IndexRow *rows=realloc(inventory_state.next,count*sizeof row);
        if (rows) { inventory_state.next=rows; inventory_state.capacity=count; }
    }
    if (inventory_state.used<inventory_state.capacity) inventory_state.next[inventory_state.used++]=row;
    return prior?2:1;
}

// Walk from a pinned directory descriptor. Never overwrite an existing target.
static int matches(int fd,const char *p,size_t n,const char *hex,size_t len) {
    unsigned char id[32];
    if (len!=64 || !root_id(fd,p,n,id,sizeof id)) return 0;
    const char digits[]="0123456789abcdef";
    for (int i=0;i<32;i++)
        if (hex[2*i]!=digits[id[i]>>4] || hex[2*i+1]!=digits[id[i]&15]) return 0;
    return 1;
}
static int stream_verified(int in,int out,const unsigned char *expected,
                           const char *rel,size_t reln,off_t prefix) {
    unsigned char hash[32];
    int r=digest(in,out,hash,PS_PHASE_COPY,rel,reln,prefix);
    child_transfer=0;
    if (r==-2) return -11;
    if (r<0) return -10;
    if (!r || memcmp(hash,expected,32)) return -4;
    if (child_wait_active()) return -10;
    if (fsync(out) || lseek(out,0,SEEK_SET)!=0) return -5;
    r=digest(out,-1,hash,PS_PHASE_VERIFY,rel,reln,0);
    if (r<0) return -10;
    if (!r || memcmp(hash,expected,32)) return -6;
    return 1;
}
int ps_pin(const char *root,size_t n,const char *id,size_t len) {
    char path[PATH_MAX];
    if (!pathbuf(path,root,n)) return -1;
    int fd=open(path,O_DIRECTORY|O_NOFOLLOW_ANY|O_CLOEXEC);
    if (fd<0 || matches(fd,root,n,id,len)) return fd;
    close(fd);
    return -1;
}
void ps_unpin(int fd) { close(fd); }
int ps_contained(int dir,const char *rel,size_t n,uint64_t inode) {
    char path[PATH_MAX];
    if (!pathbuf(path,rel,n) || path[0]=='/' || !strcmp(path,"..") ||
        !strncmp(path,"../",3) || strstr(path,"/../")) return 0;
    int fd=openat(dir,path,O_RDONLY|O_NONBLOCK|O_NOFOLLOW_ANY|O_CLOEXEC);
    if (fd<0) return 0;
    struct stat root,file;
    int ok=!fstat(dir,&root) && !fstat(fd,&file) && S_ISREG(file.st_mode) &&
        file.st_dev==root.st_dev && file.st_ino==inode;
    close(fd);
    return ok;
}
static int same_file(int dir,const char *name,int fd) {
    struct stat a,b;
    return !fstat(fd,&a) && !fstatat(dir,name,&b,AT_SYMLINK_NOFOLLOW) &&
        a.st_dev==b.st_dev && a.st_ino==b.st_ino && S_ISREG(b.st_mode);
}

// Local worker-private receipts, never inferred from names found on a drive.
// File length is the checkpoint; no offset is trusted without a byte comparison.
static int resume_dir=-1;
static void load_receipts(void);
void ps_resume_dir(const char *config,size_t n) {
    if (resume_dir>=0) close(resume_dir);
    resume_dir=-1;
    char path[PATH_MAX];
    if (!pathbuf(path,config,n)) return;
    int base=open(path,O_DIRECTORY|O_NOFOLLOW_ANY|O_CLOEXEC);
    if (base<0) return;
    if (!mkdirat(base,"Transfers",0700) || errno==EEXIST) {
        int folder=openat(base,"Transfers",O_DIRECTORY|O_NOFOLLOW|O_CLOEXEC);
        struct stat st;
        if (folder>=0 && !fstat(folder,&st) && st.st_uid==geteuid() && !(st.st_mode&077))
            resume_dir=folder;
        else if (folder>=0) close(folder);
    }
    close(base);
    if (resume_dir>=0) load_receipts();
}

typedef struct {
    unsigned char key[32];
    uint64_t nonce[2];
    ino_t inode;
    struct timespec birth;
    unsigned char checksum[32];
} TransferReceipt;

static void stage_name(char *name,const TransferReceipt *receipt) {
    snprintf(name,64,".psync-%016llx%016llx.partial",receipt->nonce[0],receipt->nonce[1]);
}

static int stage_identity(int fd,struct stat *st) {
    return !fstat(fd,st) && S_ISREG(st->st_mode) && st->st_nlink==1 &&
        st->st_ino && st->st_birthtimespec.tv_sec>0;
}

static void receipt_key(TransferReceipt *receipt,const char *sid,const char *did,
                        const unsigned char *expected,const char *rel,char *record) {
    CC_SHA256_CTX ctx;
    CC_SHA256_Init(&ctx);
    CC_SHA256_Update(&ctx,sid,64);
    CC_SHA256_Update(&ctx,did,64);
    CC_SHA256_Update(&ctx,expected,32);
    CC_SHA256_Update(&ctx,rel,(CC_LONG)strlen(rel));
    CC_SHA256_Final(receipt->key,&ctx);
    for (int k=0;k<32;k++) snprintf(record+2*k,3,"%02x",receipt->key[k]);
}

// One journal per attempt. The mapping and relative path survive source edits.
// Alternate two write-ahead checkpoints so either side of a crash during a
// write has a content witness. A torn checkpoint never authorizes deletion.
typedef struct {
    TransferReceipt stage;
    char sid[64],did[64],rel[PATH_MAX];
    unsigned char expected[32],seal[32];
} Attempt;
typedef struct {
    unsigned char seal[32];
    off_t size;
    unsigned char hash[32],sum[32];
} Witness;
typedef struct {
    unsigned char seal[32];
    uint64_t run,cancelled;
    unsigned char sum[32];
} Owner;
typedef struct { Attempt attempt; Owner owner; Witness slots[2]; } Journal;
typedef struct Pending {
    Journal data;
    char name[64];
    int protected;
    struct Pending *next;
} Pending;
static Pending *pending;
static int journal_fd=-1,stage_fd=-1,slot;
static Journal current;

// A source may legitimately contain a file with the same name as a stage.
// In that case the destination entry is now part of the user's mapping.
void ps_protect(const char *leaf,size_t n) {
    for (Pending *p=pending;p;p=p->next) {
        char name[64];
        stage_name(name,&p->data.attempt.stage);
        if (strlen(name)==n && !strncasecmp(name,leaf,n)) p->protected=1;
    }
}

static int sealed(const void *data,size_t n,const unsigned char *sum) {
    unsigned char actual[32];
    return CC_SHA256(data,(CC_LONG)n,actual) && !memcmp(actual,sum,32);
}

static void journal_name(char name[64],const Attempt *a) {
    snprintf(name,64,"stage-%016llx%016llx",a->stage.nonce[0],a->stage.nonce[1]);
}

static int read_journal(const char *name,Journal *j,int flags) {
    int fd=openat(resume_dir,name,flags|O_NOFOLLOW|O_NONBLOCK|O_CLOEXEC);
    if (fd<0) return -1;
    struct stat st;
    char key[64];
    Attempt *a=&j->attempt;
    if (!fstat(fd,&st) && S_ISREG(st.st_mode) && st.st_nlink==1 &&
        st.st_uid==geteuid() && !(st.st_mode&077) && st.st_size==sizeof *j &&
        pread(fd,j,sizeof *j,0)==sizeof *j && sealed(a,offsetof(Attempt,seal),a->seal) &&
        a->rel[0] && !a->rel[PATH_MAX-1] && a->rel[0]!='/' && strncmp(a->rel,"../",3) && !strstr(a->rel,"/../") &&
        !memcmp(a->seal,j->owner.seal,32) && sealed(&j->owner,offsetof(Owner,sum),j->owner.sum)) {
        journal_name(key,a);
        if (!strcmp(name,key)) return fd;
    }
    close(fd);
    return -1;
}

static void load_receipts(void) {
    while (pending) { Pending *p=pending; pending=p->next; free(p); }
    int fd=openat(resume_dir,".",O_DIRECTORY|O_CLOEXEC);
    if (fd<0) return;
    DIR *dir=fdopendir(fd);
    if (!dir) { close(fd); return; }
    struct dirent *entry;
    while ((entry=readdir(dir))) {
        if (strncmp(entry->d_name,"stage-",6) || strlen(entry->d_name)!=38) continue;
        Pending *p=calloc(1,sizeof *p);
        if (!p) break;
        int journal=read_journal(entry->d_name,&p->data,O_RDONLY);
        if (journal<0) { free(p); continue; }
        close(journal);
        strcpy(p->name,entry->d_name);
        p->next=pending;
        pending=p;
    }
    closedir(dir);
}

static int set_owner(int fd,Journal *j,uint64_t run,int cancelled) {
    Owner *o=&j->owner;
    memcpy(o->seal,j->attempt.seal,32);
    o->run=run;
    o->cancelled=cancelled;
    CC_SHA256(o,offsetof(Owner,sum),o->sum);
    return pwrite(fd,o,sizeof *o,offsetof(Journal,owner))==sizeof *o;
}

// If the worker is blocked in network I/O the parent can only record intent.
// A later approved worker still has to prove ownership on the mounted volume.
void ps_cancel(const char *config,size_t n) {
    if (!worker.running) return;
    stop_worker(PS_CTL_CANCEL);
    if (!run_id) return;
    ps_resume_dir(config,n);
    for (Pending *p=pending;resume_dir>=0 && p;p=p->next) {
        if (p->data.owner.run!=run_id) continue;
        Journal j;
        int fd=read_journal(p->name,&j,O_RDWR);
        if (fd<0) continue;
        if (j.owner.run==run_id && set_owner(fd,&j,0,1)) fsync(fd);
        close(fd);
    }
}

static void checkpoint(int fd,off_t size,const CC_SHA256_CTX *ctx) {
    if (fd!=stage_fd) return;
    Witness *w=&current.slots[slot];
    CC_SHA256_CTX copy=*ctx;
    memcpy(w->seal,current.attempt.seal,32);
    w->size=size;
    CC_SHA256_Final(w->hash,&copy);
    CC_SHA256(w,offsetof(Witness,sum),w->sum);
    if (journal_fd<0 || pwrite(journal_fd,w,sizeof *w,offsetof(Journal,slots)+slot*sizeof *w)==sizeof *w)
        slot^=1;
}

// Once a write returns, a subsequent truncation to the prior checkpoint is
// an independent change. Keep both candidates only across an in-flight write.
static void confirm_checkpoint(int fd,off_t size) {
    if (fd!=stage_fd || current.slots[slot^1].size!=size) return;
    current.slots[slot].size=-1;
    if (journal_fd>=0)
        pwrite(journal_fd,&current.slots[slot].size,sizeof(off_t),
               offsetof(Journal,slots)+slot*sizeof(Witness)+offsetof(Witness,size));
}

static int belongs(const Attempt *a,const char *sid,const char *did,const char *rel) {
    return !memcmp(a->sid,sid,64) && !memcmp(a->did,did,64) && !strcmp(a->rel,rel);
}

static int stable_stage(int fd,const struct stat *before) {
    struct stat after;
    return stage_identity(fd,&after) && before->st_size==after.st_size &&
        !memcmp(&before->st_mtimespec,&after.st_mtimespec,sizeof after.st_mtimespec) &&
        !memcmp(&before->st_ctimespec,&after.st_ctimespec,sizeof after.st_ctimespec);
}

// Return the matching checkpoint slot. Neither the random name nor matching
// bytes by themselves identify a PSync file.
static int witnessed(int dir,const char *name,int fd,const Journal *j,struct stat *st) {
    const TransferReceipt *r=&j->attempt.stage;
    if (!stage_identity(fd,st) || st->st_ino!=r->inode ||
        memcmp(&st->st_birthtimespec,&r->birth,sizeof r->birth) || !same_file(dir,name,fd)) return -1;
    CC_SHA256_CTX ctx;
    CC_SHA256_Init(&ctx);
    unsigned char buf[131072],hash[32];
    // A non-resumable copy still needs a content check when stopping.
    int finish_cleanup=discard_requested || (journal_fd<0 && stage_fd>=0);
    for (off_t pos=0;pos<st->st_size;) {
        if (!finish_cleanup && child_wait_active()) return -1;
        ssize_t n=pread(fd,buf,MIN(sizeof buf,(size_t)(st->st_size-pos)),pos);
        if (n<=0) return -1;
        CC_SHA256_Update(&ctx,buf,(CC_LONG)n);
        pos+=n;
    }
    CC_SHA256_Final(hash,&ctx);
    if (!stable_stage(fd,st) || !same_file(dir,name,fd)) return -1;
    for (int i=0;i<2;i++) {
        const Witness *w=&j->slots[i];
        if (w->size==st->st_size && !memcmp(w->seal,j->attempt.seal,32) &&
            sealed(w,offsetof(Witness,sum),w->sum) && !memcmp(w->hash,hash,32)) return i;
    }
    return -1;
}

static int stage_parent(const char *root,size_t rn,const Attempt *a) {
    int base=ps_pin(root,rn,a->did,64);
    if (base<0) return -1;
    char path[PATH_MAX];
    strcpy(path,a->rel);
    char *slash=strrchr(path,'/');
    if (!slash) return base;
    *slash=0;
    int dir=openat(base,path,O_DIRECTORY|O_NOFOLLOW_ANY|O_CLOEXEC);
    struct stat st,sub;
    if (dir>=0 && (fstat(base,&st) || fstat(dir,&sub) || sub.st_dev!=st.st_dev)) {
        close(dir);
        dir=-1;
    }
    close(base);
    return dir;
}

// Never unlink the original directory entry. A writer could substitute a
// different object between our last stat and unlink. Claim the entry in a
// newly created, private directory, then verify what was actually moved.
// The second random name is generated after opening that directory, and
// never exposed before the move. A failed restore must not clobber a new file.
static int remove_claimed(int parent,const char *name,int fd,const Journal *j) {
    TransferReceipt random={0};
    arc4random_buf(random.nonce,sizeof random.nonce);
    char folder[64],leaf[64];
    snprintf(folder,sizeof folder,".psync-check-%016llx%016llx",random.nonce[0],random.nonce[1]);
    if (mkdirat(parent,folder,0700)) { close(fd); return 0; }
    int dir=openat(parent,folder,O_DIRECTORY|O_NOFOLLOW|O_CLOEXEC);
    if (dir<0) { close(fd); return 0; }
    struct stat sub,entry,st;
    int removed=0;
    if (fstat(dir,&sub) || sub.st_uid!=geteuid() || (sub.st_mode&0022)) goto done;
    arc4random_buf(random.nonce,sizeof random.nonce);
    stage_name(leaf,&random);
    if (renameatx_np(parent,name,dir,leaf,RENAME_EXCL)) {
        // Finder-mounted SMB may lack exclusive rename. The private directory
        // and one-use leaf are both ours; never fall back in a shared folder.
        if (errno!=ENOTSUP && errno!=EOPNOTSUPP) goto done;
        if (!fstatat(dir,leaf,&entry,AT_SYMLINK_NOFOLLOW) || errno!=ENOENT ||
            renameat(parent,name,dir,leaf)) goto done;
    }
    // smbfs may synthesize inode numbers from the path. Only the still-open
    // descriptor validated before the move can establish continuity here.
    // Keep the recorded birth time and content checks unchanged.
    Journal claimed=*j;
    struct statfs fs;
    if (stage_identity(fd,&st) && st.st_ino!=claimed.attempt.stage.inode &&
        !fstatfs(fd,&fs) && !strcmp(fs.f_fstypename,"smbfs") && same_file(dir,leaf,fd))
        claimed.attempt.stage.inode=st.st_ino;
    if (same_file(dir,leaf,fd) && witnessed(dir,leaf,fd,&claimed,&st)>=0 &&
        stable_stage(fd,&st) && same_file(dir,leaf,fd)) {
        // Close our reader before asking Darwin to reject busy files.
        close(fd);
        fd=-1;
        if (!unlinkat(dir,leaf,AT_NODELETEBUSY)) removed=1;
    }
    if (!removed) renameatx_np(dir,leaf,parent,name,RENAME_EXCL);
done:
    if (fd>=0) close(fd);
    if (!fstatat(parent,folder,&entry,AT_SYMLINK_NOFOLLOW) && !fstat(dir,&sub) &&
        entry.st_dev==sub.st_dev && entry.st_ino==sub.st_ino) unlinkat(parent,folder,AT_REMOVEDIR);
    close(dir);
    return removed;
}

static int retire(const char *root,size_t rn,const char *record,const Attempt *expected) {
    Journal j;
    int journal=-1;
    if (record) {
        journal=read_journal(record,&j,O_RDONLY);
        if (journal<0) return 0;
    } else {
        // Small files and unavailable local storage use only this worker's
        // live checkpoint. No subsequent process can claim these stages.
        j=current;
    }
    int dir=-1,fd=-1,again=-1,removed=0;
    char name[64];
    struct stat st,a,b;
    if (memcmp(expected,&j.attempt,sizeof *expected)) goto done;
    dir=stage_parent(root,rn,expected);
    if (dir<0) goto done;
    stage_name(name,&expected->stage);
    fd=openat(dir,name,O_RDONLY|O_NOFOLLOW|O_NONBLOCK);
    if (fd<0) {
        if (errno==ENOENT && journal>=0 && same_file(resume_dir,record,journal)) unlinkat(resume_dir,record,0);
        goto done;
    }
    if (witnessed(dir,name,fd,&j,&st)<0) goto done;
    again=stage_parent(root,rn,expected);
    if (again<0 || fstat(dir,&a) || fstat(again,&b) || a.st_dev!=b.st_dev || a.st_ino!=b.st_ino ||
        (journal>=0 && !same_file(resume_dir,record,journal)) ||
        !stable_stage(fd,&st) || !same_file(again,name,fd)) goto done;
    int claimed=remove_claimed(again,name,fd,&j);
    fd=-1;
    if (claimed) {
        removed=1;
        if (journal>=0 && same_file(resume_dir,record,journal)) unlinkat(resume_dir,record,0);
    }
done:
    if (again>=0) close(again);
    if (fd>=0) close(fd);
    if (dir>=0) close(dir);
    if (journal>=0) close(journal);
    return removed;
}

// Empty relative path processes only previously cancelled attempts.
int ps_cleanup(const char *root,size_t rn,const char *sid,size_t sl,const char *did,size_t dl,
               const char *rel,size_t ln) {
    if (!pending || resume_dir<0 || sl!=64 || dl!=64) return 0;
    char path[PATH_MAX];
    if (ln && !pathbuf(path,rel,ln)) return 0;
    int count=0;
    for (Pending *p=pending;p;p=p->next) {
        Attempt *a=&p->data.attempt;
        if (p->protected || (!ln && !p->data.owner.cancelled) || !belongs(a,sid,did,ln?path:a->rel)) continue;
        if (child_wait_active()) break;
        count+=retire(root,rn,p->name,a);
    }
    return count;
}

// Hint only: never use a receipt's existence as permission to change a
// visible file, even if its bytes match the beginning of the source.
int ps_interrupted(const char *sid,size_t sl,const char *did,size_t dl,
                   const char *expected,size_t en,const char *rel,size_t ln) {
    char path[PATH_MAX],record[65];
    if (resume_dir<0 || sl!=64 || dl!=64 || en!=32 || !pathbuf(path,rel,ln)) return 0;
    for (Pending *p=pending;p;p=p->next)
        if (belongs(&p->data.attempt,sid,did,path)) return 1;
    TransferReceipt receipt={0};
    receipt_key(&receipt,sid,did,(const unsigned char *)expected,path,record);
    struct stat st;
    return !fstatat(resume_dir,record,&st,AT_SYMLINK_NOFOLLOW) && S_ISREG(st.st_mode);
}

// A lost or malformed receipt cannot authorize touching any existing file.
static int legacy_stage(int dir,int in,const char *sid,const char *did,const char *rel,
                      const unsigned char *expected,char *tmp,char *record,off_t *prefix) {
    TransferReceipt receipt={0};
    arc4random_buf(receipt.nonce,sizeof receipt.nonce);
    struct stat src,st;
    if (fstat(in,&src) || !S_ISREG(src.st_mode)) return -1;
    if (resume_dir>=0 && src.st_size>=1024*1024) {
        receipt_key(&receipt,sid,did,(const unsigned char *)expected,rel,record);
        int journal=openat(resume_dir,record,O_RDONLY|O_NOFOLLOW|O_NONBLOCK);
        if (journal>=0) {
            TransferReceipt old;
            unsigned char sum[32];
            int valid=!fstat(journal,&st) && S_ISREG(st.st_mode) && st.st_nlink==1 &&
                st.st_size==sizeof old && st.st_uid==geteuid() && !(st.st_mode&077) &&
                read(journal,&old,sizeof old)==sizeof old && !memcmp(old.key,receipt.key,32) &&
                CC_SHA256(&old,offsetof(TransferReceipt,checksum),sum) && !memcmp(sum,old.checksum,32);
            close(journal);
            if (!valid) return -2;
            stage_name(tmp,&old);
            int fd=openat(dir,tmp,O_RDWR|O_APPEND|O_NOFOLLOW|O_NONBLOCK);
            if (fd>=0) {
                if (!stage_identity(fd,&st) || st.st_ino!=old.inode ||
                    memcmp(&st.st_birthtimespec,&old.birth,sizeof old.birth) ||
                    st.st_size>src.st_size || !same_file(dir,tmp,fd)) {
                    close(fd);
                    return -2;
                }
                *prefix=st.st_size;
                memset(&current,0,sizeof current);
                current.attempt.stage=old;
                return fd;
            }
            if (errno!=ENOENT) return -2;
            if (unlinkat(resume_dir,record,0)) return -2;
        } else if (errno!=ENOENT) return -2;
    }
    *record=0;
    return -1;
}

static int open_stage(int dir,int in,const char *sid,const char *did,const char *rel,
                      const unsigned char *expected,char *tmp,char *record,off_t *prefix,int fresh) {
    struct stat src,st;
    if (fstat(in,&src) || !S_ISREG(src.st_mode)) return -1;
    *record=0;
    *prefix=0;
    if (!fresh && resume_dir>=0) {
        for (Pending *p=pending;p;p=p->next) {
            Attempt *a=&p->data.attempt;
            if (p->protected || !belongs(a,sid,did,rel) || memcmp(a->expected,expected,32) || p->data.owner.cancelled) continue;
            int journal=read_journal(p->name,&current,O_RDWR);
            if (journal<0) continue;
            if (memcmp(a,&current.attempt,sizeof *a) || current.owner.cancelled) { close(journal); continue; }
            stage_name(tmp,&a->stage);
            int fd=openat(dir,tmp,O_RDWR|O_APPEND|O_NOFOLLOW|O_NONBLOCK);
            if (fd<0) { close(journal); continue; }
            int matched=witnessed(dir,tmp,fd,&current,&st);
            if (matched>=0 && st.st_size<=src.st_size && set_owner(journal,&current,run_id,0)) {
                strcpy(record,p->name);
                journal_fd=journal;
                stage_fd=fd;
                slot=matched^1;
                *prefix=st.st_size;
                return fd;
            }
            close(fd);
            close(journal);
        }
        int legacy=legacy_stage(dir,in,sid,did,rel,expected,tmp,record,prefix);
        if (legacy>=0) stage_fd=legacy;
        else *record=0;
    }
    if (stage_fd<0) {
        if (child_wait_active()) return -1;
        memset(&current,0,sizeof current);
        arc4random_buf(current.attempt.stage.nonce,sizeof current.attempt.stage.nonce);
        stage_name(tmp,&current.attempt.stage);
        stage_fd=openat(dir,tmp,O_CREAT|O_EXCL|O_RDWR|O_NOFOLLOW,0600);
    }
    Attempt *a=&current.attempt;
    int fd=stage_fd;
    if (fd<0 || !stage_identity(fd,&st)) { stage_fd=-1; return fd; }
    memcpy(a->sid,sid,64);
    memcpy(a->did,did,64);
    strcpy(a->rel,rel);
    memcpy(a->expected,expected,32);
    a->stage.inode=st.st_ino;
    a->stage.birth=st.st_birthtimespec;
    CC_SHA256(a,offsetof(Attempt,seal),a->seal);
    slot=0;
    CC_SHA256_CTX empty;
    CC_SHA256_Init(&empty);
    if (resume_dir<0 || src.st_size<1024*1024 || *record) {
        if (!*prefix) checkpoint(fd,0,&empty);
        return fd;
    }
    journal_name(record,a);
    journal_fd=openat(resume_dir,record,O_RDWR|O_CREAT|O_EXCL|O_NOFOLLOW,0600);
    if (journal_fd>=0) {
        if (ftruncate(journal_fd,sizeof current)==0 &&
            pwrite(journal_fd,a,sizeof *a,0)==sizeof *a && set_owner(journal_fd,&current,run_id,0)) {
            checkpoint(fd,0,&empty);
            if (slot==1 && !fsync(journal_fd)) return fd;
        }
        if (same_file(resume_dir,record,journal_fd)) unlinkat(resume_dir,record,0);
        close(journal_fd);
        journal_fd=-1;
    }
    checkpoint(fd,0,&empty);
    *record=0;
    return fd;
}

static off_t resumed_bytes;
uint64_t ps_resumed(void) { return resumed_bytes; }
int ps_copy(const char *src,size_t sn,const char *root,size_t rn,
            const char *rel,size_t ln,const unsigned char *expected,size_t en,
            const char *sid,size_t sl,const char *did,size_t dl) {
    char file[PATH_MAX],base[PATH_MAX],tail[PATH_MAX],disp[PATH_MAX],tmp[64],record[65]={0};
    resumed_bytes=0;
    if (en!=32 || !pathbuf(file,src,sn) || !pathbuf(base,root,rn) ||
        !pathbuf(tail,rel,ln) || tail[0]=='/') return 0;
    memcpy(disp,tail,ln+1);
    // Check before touching the destination so a paused/cancelled job creates
    // no directories or staging files.
    if (child_wait_active()) return -10;
    int source=open(file,O_DIRECTORY|O_NOFOLLOW_ANY);
    int dir=open(base,O_DIRECTORY|O_NOFOLLOW_ANY);
    int ok=-1,in=-1,fd=-1;
    char *part=tail,*next;
    struct stat a,b;
    if (!matches(source,src,sn,sid,sl) || !matches(dir,root,rn,did,dl) ||
        fstat(dir,&a) || !strcmp(tail,"..") || !strncmp(tail,"../",3) ||
        strstr(tail,"/../")) goto done;
    in=openat(source,tail,O_RDONLY|O_NOFOLLOW_ANY|O_NONBLOCK);
    if (in<0) goto done;
    ok=-2;
    while ((next=strchr(part,'/'))) {
        *next=0;
        if (!*part || !strcmp(part,"..") || !strcmp(part,".")) goto done;
        if (mkdirat(dir,part,0755) && errno!=EEXIST) goto done;
        int child=openat(dir,part,O_DIRECTORY|O_NOFOLLOW);
        if (child<0) goto done;
        close(dir);
        dir=child;
        if (fstat(dir,&b) || b.st_dev!=a.st_dev) goto done;
        part=next+1;
    }
    if (child_wait_active()) { ok=-10; goto done; }
    if (!fstatat(dir,part,&b,AT_SYMLINK_NOFOLLOW) || errno!=ENOENT) { ok=-8; goto done; }
    ok=-3;
    fd=open_stage(dir,in,sid,did,disp,expected,tmp,record,&resumed_bytes,0);
    if (fd<0) { if (child_wait_active()) ok=-10; goto done; }
    ok=stream_verified(in,fd,expected,disp,ln,resumed_bytes);
    if (ok==-11 && !child_wait_active() && lseek(in,0,SEEK_SET)==0) {
        // The saved prefix disagrees. Never truncate it or append further.
        if (journal_fd>=0) close(journal_fd);
        journal_fd=stage_fd=-1;
        close(fd);
        fd=open_stage(dir,in,sid,did,disp,expected,tmp,record,&resumed_bytes,1);
        if (fd<0) goto done;
        ok=stream_verified(in,fd,expected,disp,ln,0);
    }
    if (ok==1) {
        if (fstat(fd,&b) || b.st_nlink!=1 || !same_file(dir,tmp,fd)) {
            ok=-7;
        } else if (child_wait_active()) {
            ok=-10;
        } else if (!renameatx_np(dir,tmp,dir,part,RENAME_EXCL)) {
            ok=1;
        } else {
            int error=errno;
            ok=-8;
            // SMB servers may reject exclusive rename and hard links. O_EXCL
            // preserves no-clobber semantics. The public name belongs to
            // the user as soon as it exists, including after interruption.
            if ((error==ENOTSUP || error==EOPNOTSUPP) && lseek(fd,0,SEEK_SET)==0) {
                int final=openat(dir,part,O_CREAT|O_EXCL|O_RDWR|O_NOFOLLOW,0600);
                if (final>=0) {
                    int res=stream_verified(fd,final,expected,disp,ln,0);
                    if (!same_file(dir,part,final)) res=-7;
                    if (close(final) || res!=1) ok=-9;
                    else ok=1;
                }
            }
        }
    }
    // Keep recoverable stages on failure. Never remove a public SMB file.
    if (journal_fd>=0) {
        if (ok==1 && !same_file(dir,tmp,fd)) {
            if (same_file(resume_dir,record,journal_fd)) unlinkat(resume_dir,record,0);
        } else if (ok==1 || discard_requested) {
            if (discard_requested && set_owner(journal_fd,&current,0,1)) fsync(journal_fd);
            // Let SMB settle the writer's size and timestamps before opening
            // an independent handle to validate the last checkpoint.
            close(fd);
            fd=-1;
            retire(root,rn,record,&current.attempt);
        } else {
            set_owner(journal_fd,&current,0,0);
        }
        close(journal_fd);
        journal_fd=stage_fd=-1;
    } else if (stage_fd>=0) {
        if (same_file(dir,tmp,fd) && (!resumed_bytes || ok==1 || discard_requested)) {
            close(fd);
            fd=-1;
            retire(root,rn,NULL,&current.attempt);
        }
        if (*record && ok==1) unlinkat(resume_dir,record,0);
        stage_fd=-1;
    }
done:
    if (fd>=0) close(fd);
    if (in>=0) close(in);
    if (source>=0) close(source);
    if (dir>=0) close(dir);
    return ok;
}
