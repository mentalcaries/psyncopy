// Instrument only the test dylib: force the SMB fallback even on APFS and
// simulate a second client's edit when the public file is flushed.
#import <Foundation/Foundation.h>
#include <unistd.h>
#include <fcntl.h>
#include <errno.h>
#include <stdio.h>
#include <spawn.h>
#include <sys/wait.h>

static int flushes;
static int interrupt_flush(int fd);
static int open_status=-1;
static int capture_open(pid_t *pid,const char *program,const posix_spawn_file_actions_t *actions,
                        const posix_spawnattr_t *attr,char *const argv[],char *const envp[]) {
    assert(!strcmp(program,"/usr/bin/open"));
    assert(!strcmp(argv[1],"-R") && !argv[3]);
    int rc=posix_spawn(pid,program,actions,attr,argv,envp);
    if (!rc) {
        assert(waitpid(*pid,&open_status,0)==*pid);
        *pid=0;
    }
    return rc;
}
int wait_for_open(void) { return open_status; }
static int unsupported(int a,const char *b,int c,const char *d,unsigned flags) {
    errno=ENOTSUP;
    return -1;
}
#define renameatx_np unsupported
#define fsync interrupt_flush
#define posix_spawn capture_open
#include "../mac.m"
#undef posix_spawn
#undef fsync
#undef renameatx_np

int progress_sample(char *out,size_t cap,int stalled) {
    reset_progress();
    sample.position=1;
    sample.planned=100;
    sample.logical=25;
    sample.phase=PS_PHASE_COPY;
    return (int)format_sample(out,cap,received_ns+(stalled?11000000000ull:0));
}

static int interrupt_flush(int fd) {
    if (++flushes==2) {
        const char edit[]="independent edit";
        assert(pwrite(fd,edit,sizeof edit-1,0)==sizeof edit-1);
        child_cancel=1;
    }
    return fsync(fd);
}

void interrupt_public_copy(void) {
    int pair[2];
    assert(socketpair(AF_UNIX,SOCK_DGRAM,0,pair)==0);
    child_fd=pair[0];
    assert(fcntl(child_fd,F_SETFL,O_NONBLOCK)==0);
}
