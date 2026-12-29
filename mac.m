#import <Foundation/Foundation.h>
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
#define PS_MSG_VERSION  1
#define PS_EXIT_CANCELLED 8

enum { PS_PHASE_SCAN=0, PS_PHASE_COPY=1, PS_PHASE_VERIFY=2 };
enum { PS_CTL_RESUME=0, PS_CTL_PAUSE=1, PS_CTL_CANCEL=2 };

typedef struct {
    uint32_t magic;
    uint16_t version;
    uint16_t flags;
    int32_t phase;
    uint32_t nlen;
    uint64_t done,total;
    uint64_t files_done,files_total,ordinal;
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

static void child_send(void) {
    if (child_fd<0 || child_chan_dead) return;
    ps_pmsg m;
    memset(&m,0,sizeof m);
    m.magic=PS_MSG_MAGIC;
    m.version=PS_MSG_VERSION;
    m.phase=child_phase;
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
    do { r=send(child_fd,&m,sizeof m,0); } while (r<0 && errno==EINTR);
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
            else if (c.cmd==PS_CTL_CANCEL) { child_cancel=1; child_paused=0; }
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

typedef struct {
    int have;
    int phase;
    char path[PATH_MAX];
    size_t plen;
    uint64_t done,total;
    uint64_t files_done,files_total,ordinal;
} ps_pstate;

static ps_pstate pstate;
static double pr_rate=0;
static uint64_t pr_last_done=0,pr_last_ns=0;
static int pr_have=0,pr_phase=-1;
static char pr_path[PATH_MAX];
static size_t pr_plen=0;

static void close_ipc(void) {
    if (ipc_fd>=0) { close(ipc_fd); ipc_fd=-1; }
}

static void reset_progress(void) {
    memset(&pstate,0,sizeof pstate);
    pstate.phase=-1;
    pr_rate=0;
    pr_last_done=pr_last_ns=0;
    pr_have=0;
    pr_phase=-1;
    pr_plen=0;
}

static void send_ctl(int cmd) {
    if (ipc_fd<0) return;
    ps_cmsg c={PS_CTL_MAGIC,cmd};
    ssize_t r;
    do { r=send(ipc_fd,&c,sizeof c,0); } while (r<0 && errno==EINTR);
}

static void parent_apply(const ps_pmsg *m,uint64_t now) {
    int same=pstate.have && m->phase==pstate.phase && m->nlen==pstate.plen &&
        (m->nlen==0 || !memcmp(m->path,pstate.path,m->nlen));
    pstate.have=1;
    pstate.phase=m->phase;
    pstate.plen=m->nlen;
    if (m->nlen) memcpy(pstate.path,m->path,m->nlen);
    if (m->nlen<PATH_MAX) pstate.path[m->nlen]=0; else pstate.path[PATH_MAX-1]=0;
    pstate.done=m->done;
    pstate.total=m->total;
    pstate.files_done=m->files_done;
    pstate.files_total=m->files_total;
    pstate.ordinal=m->ordinal;
    if (!same || m->phase!=pr_phase || m->nlen!=pr_plen ||
        (m->nlen && memcmp(pr_path,m->path,m->nlen))) {
        pr_phase=m->phase;
        pr_plen=m->nlen;
        if (m->nlen) memcpy(pr_path,m->path,m->nlen);
        pr_rate=0;
        pr_last_done=m->done;
        pr_last_ns=now;
        pr_have=1;
        return;
    }
    if (!pr_have || m->done<pr_last_done) {
        pr_rate=0;
        pr_last_done=m->done;
        pr_last_ns=now;
        pr_have=1;
        return;
    }
    uint64_t dt=now-pr_last_ns;
    if (dt>=100000000ull) {
        uint64_t dd=m->done-pr_last_done;
        double inst=(double)dd/((double)dt/1e9);
        pr_rate=pr_rate>0 ? pr_rate*0.6+inst*0.4 : inst;
        pr_last_done=m->done;
        pr_last_ns=now;
    }
}

static void ipc_drain(uint64_t now) {
    if (ipc_fd<0) return;
    ps_pmsg m,last;
    int got=0;
    for (;;) {
        ssize_t r=recv(ipc_fd,&m,sizeof m,0);
        if (r<0) {
            if (errno==EINTR) continue;
            break;
        }
        if (r==0) break;
        if (r==(ssize_t)sizeof m && m.magic==PS_MSG_MAGIC &&
            m.version==PS_MSG_VERSION && m.phase>=PS_PHASE_SCAN &&
            m.phase<=PS_PHASE_VERIFY && m.nlen<PATH_MAX) {
            last=m;
            got=1;
        }
    }
    if (got) parent_apply(&last,now);
}

static void append_piece(char *line,size_t cap,const char *piece) {
    if (!piece || !*piece) return;
    size_t len=strlen(line);
    static const char sep[]=" \xE2\x80\xA2 ";
    if (len && len+sizeof sep-1<cap) {
        memcpy(line+len,sep,sizeof sep-1);
        len+=sizeof sep-1;
        line[len]=0;
    }
    size_t pl=strlen(piece);
    if (len+pl<cap) memcpy(line+len,piece,pl+1);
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

static size_t format_progress_line(char *out,size_t cap) {
    if (!pstate.have) return 0;
    char line[2048];
    line[0]=0;
    char piece[256];
    if (parent_paused) append_piece(line,sizeof line,"Paused");
    const char *label=pstate.phase==PS_PHASE_SCAN ? "Scanning" :
        (pstate.phase==PS_PHASE_COPY ? "Copying" : "Verifying");
    append_piece(line,sizeof line,label);
    if (pstate.files_total>0) {
        uint64_t d=pstate.files_done>pstate.files_total ? pstate.files_total : pstate.files_done;
        snprintf(piece,sizeof piece,"%llu of %llu",(unsigned long long)d,
                 (unsigned long long)pstate.files_total);
        append_piece(line,sizeof line,piece);
    } else if (pstate.files_done>0) {
        snprintf(piece,sizeof piece,"%llu files",(unsigned long long)pstate.files_done);
        append_piece(line,sizeof line,piece);
    } else if (pstate.ordinal>0) {
        snprintf(piece,sizeof piece,"file %llu",(unsigned long long)pstate.ordinal);
        append_piece(line,sizeof line,piece);
    }
    char name[128];
    if (display_name(pstate.path,pstate.plen,name,sizeof name)>0) append_piece(line,sizeof line,name);
    if (pstate.total>0) {
        uint64_t done=pstate.done>pstate.total ? pstate.total : pstate.done;
        if (pstate.total>=1000000ull) {
            format_bytes_pair(piece,sizeof piece,done,pstate.total);
            append_piece(line,sizeof line,piece);
        }
        double pct=100.0*(double)done/(double)pstate.total;
        if (pct>100.0) pct=100.0;
        if (pstate.phase!=PS_PHASE_SCAN) {
            if (pr_rate>0) {
                format_rate(piece,sizeof piece,pr_rate);
                append_piece(line,sizeof line,piece);
            }
            snprintf(piece,sizeof piece,"%.0f%%",pct);
            append_piece(line,sizeof line,piece);
            if (pr_rate>0 && done<pstate.total) {
                double secs=(double)(pstate.total-done)/pr_rate;
                char eta[64];
                format_eta(eta,sizeof eta,secs);
                snprintf(piece,sizeof piece,"~%s",eta);
                append_piece(line,sizeof line,piece);
            }
        } else {
            snprintf(piece,sizeof piece,"%.0f%%",pct);
            append_piece(line,sizeof line,piece);
        }
    }
    size_t len=strlen(line);
    if (len>=cap) {
        len=cap-1;
        while (len>0 && (((unsigned char)line[len]&0xC0)==0x80)) len--;
    }
    memcpy(out,line,len);
    out[len]=0;
    return len;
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
void ps_stop(void) {
    if (worker.running) {
        run_cancelled = 1;
        send_ctl(PS_CTL_CANCEL);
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

void ps_pause(int paused) {
    paused = paused ? 1 : 0;
    if (!worker || !worker.running || ipc_fd<0) return;
    if (paused==parent_paused) return;
    parent_paused = paused;
    send_ctl(paused ? PS_CTL_PAUSE : PS_CTL_RESUME);
}

size_t ps_poll(char *out,size_t cap) {
    @autoreleasepool {
        if (!out || !cap) return 0;
        out[0]=0;
        if (!worker_launched || !worker.running) return 0;
        ipc_drain(ps_now_ns());
        return format_progress_line(out,cap);
    }
}

static void parent_gone(void *unused) { (void)unused; _exit(7); }
int ps_parent(void) {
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

// Returns 1 ok, 0 error, -1 cancelled.
static int digest(int fd, int dest, unsigned char *out,int phase,
                  const char *rel,size_t reln) {
    struct stat a,b;
    if (fstat(fd,&a) || !S_ISREG(a.st_mode)) return 0;
    if (child_wait_active()) return -1;
    CC_SHA256_CTX ctx;
    CC_SHA256_Init(&ctx);
    unsigned char buf[131072];
    ssize_t n;
    uint64_t total=a.st_size>0 ? (uint64_t)a.st_size : 0;
    uint64_t done=0;
    if (rel && reln) child_report(phase,rel,reln,0,total,1);
    while ((n=read(fd,buf,sizeof buf))>0) {
        if (child_wait_active()) return -1;
        CC_SHA256_Update(&ctx,buf,(CC_LONG)n);
        if (dest>=0 && write(dest,buf,n)!=n) return 0;
        done+=(uint64_t)n;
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
    int ok=digest(fd,-1,out,phase,file,strlen(file))==1;
    close(fd);
    return ok;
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
                           const char *rel,size_t reln) {
    unsigned char hash[32];
    int r=digest(in,out,hash,PS_PHASE_COPY,rel,reln);
    if (r<0) return -10;
    if (!r || memcmp(hash,expected,32)) return -4;
    if (child_wait_active()) return -10;
    if (fsync(out) || lseek(out,0,SEEK_SET)!=0) return -5;
    r=digest(out,-1,hash,PS_PHASE_VERIFY,rel,reln);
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
int ps_copy(const char *src,size_t sn,const char *root,size_t rn,
            const char *rel,size_t ln,const unsigned char *expected,size_t en,
            const char *sid,size_t sl,const char *did,size_t dl) {
    char file[PATH_MAX],base[PATH_MAX],tail[PATH_MAX],disp[PATH_MAX],tmp[64];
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
    snprintf(tmp,sizeof tmp,".psync-%08x%08x.partial",arc4random(),arc4random());
    ok=-3;
    fd=openat(dir,tmp,O_CREAT|O_EXCL|O_RDWR|O_NOFOLLOW,0600);
    if (fd<0) goto done;
    ok=stream_verified(in,fd,expected,disp,ln);
    if (ok==1) {
        if (!same_file(dir,tmp,fd)) {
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
                    int res=stream_verified(fd,final,expected,disp,ln);
                    if (!same_file(dir,part,final)) res=-7;
                    if (close(final) || res!=1) ok=-9;
                    else ok=1;
                }
            }
        }
    }
    // Remove the hidden staging file whenever it is still ours (failure,
    // cancellation, or a successful SMB fallback that left it in place).
    if (fd>=0 && same_file(dir,tmp,fd)) unlinkat(dir,tmp,0);
done:
    if (fd>=0) close(fd);
    if (in>=0) close(in);
    if (source>=0) close(source);
    if (dir>=0) close(dir);
    return ok;
}
