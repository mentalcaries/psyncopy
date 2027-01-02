// One invocation per worker, so retries can only use state persisted on disk.
#import <Foundation/Foundation.h>
#include <fcntl.h>
#include <stdio.h>
#include <unistd.h>

static const char *mode;
static int fallback;
static int control;
static int offline;
static int race_cleanup;
static ssize_t tracked_read(int fd,void *buf,size_t len,off_t offset) {
    ssize_t n=pread(fd,buf,len,offset);
    if (race_cleanup && n>0 && !offset) {
        char path[PATH_MAX];
        assert(!fcntl(fd,F_GETPATH,path));
        const char *ext=strrchr(path,'.');
        if (ext && !strcmp(ext,".partial")) {
            int other=open(path,O_WRONLY|O_NOFOLLOW);
            assert(other>=0 && pwrite(other,"independent",11,0)==11);
            assert(!fsync(other));
            close(other);
            race_cleanup=0;
        }
    }
    return n;
}
static off_t public_written;
static int tracked_rename(int from,const char *src,int to,const char *dest,unsigned flags) {
    if (from!=to) {
        if (offline) { errno=ENOTCONN; return -1; }
        if (!strncmp(mode,"claim-",6) && !strncmp(src,".psync-",7) && faccessat(from,".saved",F_OK,0)) {
            if (!strcmp(mode,"claim-replace")) {
                assert(!renameat(from,src,from,".saved"));
            } else {
                int marker=openat(from,".saved",O_CREAT|O_EXCL|O_WRONLY,0600);
                assert(marker>=0);
                close(marker);
            }
            int edit=openat(from,src,O_CREAT|O_WRONLY|O_NOFOLLOW,0600);
            assert(edit>=0 && pwrite(edit,"late edit",9,0)==9);
            assert(!fsync(edit));
            close(edit);
        }
        return renameatx_np(from,src,to,dest,flags);
    }
    if (strncmp(mode,"smb-",4)) return renameatx_np(from,src,to,dest,flags);
    assert(flags==RENAME_EXCL);
    fallback=1;
    errno=ENOTSUP;
    return -1;
}

static ssize_t tracked_write(int fd,const void *data,size_t n);
static int tracked_unlink(int fd,const char *name,int flags) {
    if (offline) { errno=ENOTCONN; return -1; }
    return unlinkat(fd,name,flags);
}
#define unlinkat tracked_unlink
#define pread tracked_read
#define renameatx_np tracked_rename
#define write tracked_write
#include "../mac.m"
#undef write
#undef renameatx_np
#undef unlinkat
#undef pread

static off_t first=-1, written;

static void observe(int fd,off_t offset,ssize_t count) {
    char path[PATH_MAX];
    if (count<=0 || fcntl(fd,F_GETPATH,path)) return;
    const char *ext=strrchr(path,'.');
    if (!ext || strcmp(ext,".partial")) return; // exclude state and SMB public writes
    if (first<0) first=offset;
    assert(offset==first+written);
    written+=count;
    if ((!strcmp(mode,"small-edit") || !strcmp(mode,"no-receipt-edit")) && written>=131072) {
        int edit=open(path,O_WRONLY|O_NOFOLLOW);
        assert(edit>=0 && pwrite(edit,"changed",7,0)==7);
        close(edit);
        ps_cmsg cancel={PS_CTL_MAGIC,PS_CTL_CANCEL};
        assert(send(control,&cancel,sizeof cancel,0)==sizeof cancel);
    }
    if (!strcmp(mode,"early") && written>=512*1024) _exit(77);
    if (written>=2*1024*1024) {
        if (!strcmp(mode,"crash")) _exit(77);
        if (!strcmp(mode,"cancel") || !strcmp(mode,"quit") || !strcmp(mode,"offline")) {
            offline=!strcmp(mode,"offline");
            ps_cmsg c={PS_CTL_MAGIC,!strcmp(mode,"quit") ? PS_CTL_QUIT : PS_CTL_CANCEL};
            assert(send(control,&c,sizeof c,0)==sizeof c);
        }
    }
}

static ssize_t tracked_write(int fd,const void *data,size_t n) {
    if (fallback && !strcmp(mode,"smb-fail") && public_written>=2*1024*1024) {
        errno=EIO;
        return -1;
    }
    ssize_t count=write(fd,data,n);
    if (fallback && count>0) public_written+=count;
    if (count>0) observe(fd,lseek(fd,0,SEEK_CUR)-count,count);
    return count;
}

static void identity(const char *root,char hex[65]) {
    unsigned char raw[32];
    assert(ps_identity(root,strlen(root),raw,sizeof raw));
    for (int i=0;i<32;i++) sprintf(hex+2*i,"%02x",raw[i]);
}

int main(int argc,char **argv) {
    char sid[65],did[65];
    if (argc==2) {
        identity(argv[1],did);
        puts(did);
        return 0;
    }
    assert(argc==7);
    mode=argv[1];
    const char *config=argv[2],*src=argv[3],*dest=argv[4],*rel=argv[5];
    char path[PATH_MAX];
    assert(snprintf(path,sizeof path,"%s/%s",src,rel)<sizeof path);
    unsigned char expected[32];
    assert(ps_hash(path,strlen(path),expected,sizeof expected));
    identity(src,sid);
    if (*argv[6]) {
        assert(strlen(argv[6])==64);
        strcpy(did,argv[6]);
    } else identity(dest,did);
    int pair[2];
    assert(socketpair(AF_UNIX,SOCK_DGRAM,0,pair)==0);
    child_fd=pair[0];
    control=pair[1];
    assert(fcntl(child_fd,F_SETFL,O_NONBLOCK)==0);
    if (strcmp(mode,"no-receipt-edit")) ps_resume_dir(config,strlen(config));
    ps_cleanup(dest,strlen(dest),sid,64,did,64,"",0);
    if (!strcmp(mode,"reconnect")) { puts("0 0 0"); return 0; }
    int result=ps_copy(src,strlen(src),dest,strlen(dest),rel,strlen(rel),
                       expected,sizeof expected,sid,64,did,64);
    if (result==1 && first>=0) assert(ps_resumed()==(uint64_t)first);
    if (result==1 && strcmp(mode,"verify-fail")) {
        char visible[PATH_MAX];
        unsigned char actual[32];
        assert(snprintf(visible,sizeof visible,"%s/%s",dest,rel)<sizeof visible);
        assert(ps_hash(visible,strlen(visible),actual,sizeof actual) && !memcmp(expected,actual,32));
        race_cleanup=!strcmp(mode,"race");
        ps_cleanup(dest,strlen(dest),sid,64,did,64,rel,strlen(rel));
        assert(!race_cleanup);
    }
    if (result==1 && !strcmp(mode,"smb-retry")) {
        struct stat st;
        assert(!stat(path,&st));
        assert(fallback && public_written==st.st_size);
        assert(ps_resumed()==(uint64_t)st.st_size);
    }
    printf("%d %lld %lld\n",result,first,written);
    return 0;
}
