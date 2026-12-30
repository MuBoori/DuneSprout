#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>
#include "json_scan.h"

static size_t reference(const unsigned char *s, size_t length, size_t offset) {
  if (offset > length) return length;
  for (size_t i=offset; i<length; i++)
    if (s[i]<32 || s[i]=='"' || s[i]=='\\') return i;
  return length;
}
static void check(const unsigned char *s, size_t n, size_t offset) {
  size_t want=reference(s,n,offset);
  size_t got=framework_json_scan_bytes(s,n,offset);
  if (want!=got) {fprintf(stderr,"n=%zu offset=%zu want=%zu got=%zu\n",n,offset,want,got);abort();}
}
int main(void) {
  long page=sysconf(_SC_PAGESIZE);
  if(page<4096)abort();
  unsigned char *memory=mmap(NULL,(size_t)page*2,PROT_READ|PROT_WRITE,MAP_PRIVATE|MAP_ANON,-1,0);
  if(memory==MAP_FAILED)abort();
  if(mprotect(memory+page,(size_t)page,PROT_NONE)!=0)abort();
  const size_t tails[]={127,128,129,255,256,257,4095,4096};
  for (size_t case_id=0;case_id<80+sizeof(tails)/sizeof(tails[0]);case_id++) {
    size_t n=case_id<80 ? case_id : tails[case_id-80];
    unsigned char *text=memory+page-n;
    memset(text,'a',n);
    check(text,n,0); check(text,n,n); check(text,n,n+1); check(text,n,SIZE_MAX);
    for (size_t pos=0;pos<n;pos++) {
      if(n>=80 && pos!=0 && pos!=1 && pos!=15 && pos!=16 && pos!=17 && pos!=n/2 && pos!=n-1)continue;
      for(unsigned byte=0;byte<256;byte++) {
        text[pos]=(unsigned char)byte;
        check(text,n,0);check(text,n,pos);check(text,n,pos+1);check(text,n,n);
      }
      text[pos]='a';
    }
    if(n>32){text[15]='"';text[16]='\\';text[n-1]=0;check(text,n,0);check(text,n,16);check(text,n,17);}
  }
  if(munmap(memory,(size_t)page*2)!=0)abort();
  printf("Guard-page byte/offset corpus passed; backend=%s\n",FRAMEWORK_JSON_SCAN_NEON ? "NEON" : "scalar");
  return 0;
}
