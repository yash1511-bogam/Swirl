// The few parts of curl's stable interface that ccurl.c uses. Swift's Android SDK comes with the library, but
// without its headers.
#include <stdint.h>
#include <stdlib.h>
typedef int CURLcode;
typedef int64_t curl_off_t;
struct curl_slist;
#define CURLE_OK 0
#define CURL_GLOBAL_DEFAULT 3L
#define CURL_READFUNC_ABORT 0x10000000
#define CURLUSESSL_NONE 0
#define CURLUSESSL_ALL 3
#define CURL_SSLVERSION_TLSv1_2 6
#define CURL_SSLVERSION_MAX_TLSv1_2 (6 << 16)
#define CURLFTPMETHOD_NOCWD 2
enum {
  CURLOPT_WRITEDATA = 10001, CURLOPT_URL = 10002, CURLOPT_RANGE = 10007, CURLOPT_READDATA = 10009, CURLOPT_WRITEFUNCTION = 20011,
  CURLOPT_READFUNCTION = 20012, CURLOPT_QUOTE = 10028, CURLOPT_SSLVERSION = 32, CURLOPT_CUSTOMREQUEST = 10036, CURLOPT_NOPROGRESS = 43,
  CURLOPT_NOBODY = 44, CURLOPT_UPLOAD = 46, CURLOPT_APPEND = 50, CURLOPT_XFERINFODATA = 10057, CURLOPT_CAINFO = 10065,
  CURLOPT_CONNECTTIMEOUT = 78, CURLOPT_NOSIGNAL = 99, CURLOPT_SERVER_RESPONSE_TIMEOUT = 112, CURLOPT_USE_SSL = 119,
  CURLOPT_FTP_SKIP_PASV_IP = 137, CURLOPT_FTP_FILEMETHOD = 138, CURLOPT_USERNAME = 10173, CURLOPT_PASSWORD = 10174, CURLOPT_TCP_KEEPALIVE = 213,
  CURLOPT_XFERINFOFUNCTION = 20219, CURLOPT_PROTOCOLS_STR = 10318
};
#define CURLINFO_RESPONSE_CODE 0x200002
CURLcode curl_global_init(long flags);
void *curl_easy_init(void);
void curl_easy_cleanup(void *handle);
void curl_easy_reset(void *handle);
CURLcode curl_easy_setopt(void *handle, int option, ...);
CURLcode curl_easy_perform(void *handle);
CURLcode curl_easy_getinfo(void *handle, int info, ...);
struct curl_slist *curl_slist_append(struct curl_slist *list, const char *text);
void curl_slist_free_all(struct curl_slist *list);
