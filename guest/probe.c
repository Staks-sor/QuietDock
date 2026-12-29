// SPDX-License-Identifier: GPL-2.0-or-later
#include <arpa/inet.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <sys/time.h>
#include <sys/socket.h>
#include <signal.h>
#include <fcntl.h>

int main(void) {
    char id[33] = {0};
    FILE *f = fopen("instance", "r");
    if (f) {
        if (fscanf(f,"%32[0-9a-f]",id)!=1 || strlen(id)!=32) return 2;
        fclose(f);
    } else {
        unsigned char bytes[16];
        int random = open("/dev/urandom",O_RDONLY);
        if (random<0 || read(random,bytes,16)!=16) return 3;
        close(random);
        for(int i=0;i<16;i++) snprintf(id+2*i,3,"%02x",bytes[i]);
        f = fopen("instance","wx");
        if (!f || fprintf(f,"%s\n",id)<0 || fflush(f) || fsync(fileno(f)) || fclose(f)) return 4;
    }
    int s = socket(AF_INET, SOCK_STREAM,0), yes=1;
    struct sockaddr_in a={.sin_family=AF_INET,.sin_port=htons(8080),.sin_addr.s_addr=htonl(INADDR_ANY)};
    if(s<0 || setsockopt(s,SOL_SOCKET,SO_REUSEADDR,&yes,sizeof yes) ||
       bind(s,(struct sockaddr *)&a,sizeof a) || listen(s,12)) return 5;
    signal(SIGPIPE,SIG_IGN);
    for (;;) {
        int c=accept(s,NULL,NULL);
        if(c<0) continue;
        struct timeval tv={.tv_sec=3};
        setsockopt(c,SOL_SOCKET,SO_RCVTIMEO,&tv,sizeof tv);
        char buf[2048];
        if(read(c,buf,sizeof buf)>0)
            dprintf(c,"HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nCache-Control: no-store\r\nConnection: close\r\n\r\nQuietDock OK %s\n",id);
        close(c);
    }
}
