// The few parts of curl's stable interface that ccurl.c uses. Swift's Android SDK comes with the library, but
// without its headers. The numbers are curl's own, which never change.
#include <stdint.h>
#include <stdlib.h>
typedef void CURL;
typedef int CURLcode;
typedef int64_t curl_off_t;
struct curl_slist {
  char *data;
  struct curl_slist *next;
};
struct curl_certinfo {
  int num_of_certs;
  struct curl_slist **certinfo;
};
// The start of what curl_version_info gives, the same in every version.
typedef struct {
  int age;
  const char *version;
  unsigned int version_num;
  const char *host;
  int features;
  const char *ssl_version;
} curl_version_info_data;
#define CURLE_OK 0
#define CURLE_BAD_FUNCTION_ARGUMENT 43
#define CURL_GLOBAL_DEFAULT 3L
#define CURLVERSION_FIRST 0
#define CURL_READFUNC_ABORT 0x10000000
#define CURLUSESSL_NONE 0
#define CURLUSESSL_ALL 3
#define CURLFTPAUTH_TLS 2
#define CURL_SSLVERSION_TLSv1_2 6
#define CURL_SSLVERSION_TLSv1_3 7
#define CURL_SSLVERSION_MAX_DEFAULT (1 << 16)
#define CURL_SSLVERSION_MAX_TLSv1_2 (6 << 16)
#define CURL_SSLVERSION_MAX_TLSv1_3 (7 << 16)
#define CURL_HTTP_VERSION_1_1 2
#define CURLFTPMETHOD_NOCWD 2
enum {
  CURLOPT_WRITEDATA = 10001, CURLOPT_URL = 10002, CURLOPT_PROXY = 10004, CURLOPT_RANGE = 10007, CURLOPT_READDATA = 10009,
  CURLOPT_WRITEFUNCTION = 20011, CURLOPT_READFUNCTION = 20012, CURLOPT_LOW_SPEED_LIMIT = 19, CURLOPT_LOW_SPEED_TIME = 20,
  CURLOPT_HTTPHEADER = 10023, CURLOPT_QUOTE = 10028, CURLOPT_HEADERDATA = 10029, CURLOPT_SSLVERSION = 32, CURLOPT_CUSTOMREQUEST = 10036,
  CURLOPT_NOPROGRESS = 43, CURLOPT_NOBODY = 44, CURLOPT_UPLOAD = 46, CURLOPT_APPEND = 50, CURLOPT_FOLLOWLOCATION = 52,
  CURLOPT_XFERINFODATA = 10057, CURLOPT_SSL_VERIFYPEER = 64, CURLOPT_CAINFO = 10065, CURLOPT_CONNECTTIMEOUT = 78,
  CURLOPT_HEADERFUNCTION = 20079, CURLOPT_SSL_VERIFYHOST = 81, CURLOPT_HTTP_VERSION = 84, CURLOPT_NOSIGNAL = 99,
  CURLOPT_SERVER_RESPONSE_TIMEOUT = 112, CURLOPT_INFILESIZE_LARGE = 30115, CURLOPT_USE_SSL = 119, CURLOPT_FTPSSLAUTH = 129,
  CURLOPT_FTP_SKIP_PASV_IP = 137, CURLOPT_FTP_FILEMETHOD = 138, CURLOPT_CONNECT_ONLY = 141, CURLOPT_CERTINFO = 172,
  CURLOPT_USERNAME = 10173, CURLOPT_PASSWORD = 10174, CURLOPT_NOPROXY = 10177, CURLOPT_TCP_KEEPALIVE = 213,
  CURLOPT_XFERINFOFUNCTION = 20219, CURLOPT_PINNEDPUBLICKEY = 10230, CURLOPT_PROTOCOLS_STR = 10318
};
#define CURLINFO_RESPONSE_CODE 0x200002
#define CURLINFO_CERTINFO 0x400022
#define CURLINFO_CONN_ID 0x600040
CURLcode curl_global_init(long flags);
curl_version_info_data *curl_version_info(int age);
CURL *curl_easy_init(void);
void curl_easy_cleanup(CURL *handle);
void curl_easy_reset(CURL *handle);
CURLcode curl_easy_setopt(CURL *handle, int option, ...);
CURLcode curl_easy_perform(CURL *handle);
CURLcode curl_easy_getinfo(CURL *handle, int info, ...);
struct curl_slist *curl_slist_append(struct curl_slist *list, const char *text);
void curl_slist_free_all(struct curl_slist *list);
