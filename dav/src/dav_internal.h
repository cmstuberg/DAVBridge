/* libppcdav internals: shared between the library's own files only. */
#ifndef DAV_INTERNAL_H
#define DAV_INTERNAL_H

#include "ppcdav.h"
#include <stdarg.h>

/* ---- growable buffer (always NUL-terminated) ---- */
typedef struct { char *p; size_t n, cap; int oom; } dbuf;
void  db_put(dbuf *b, const void *d, size_t n);
void  db_puts(dbuf *b, const char *s);
void  db_printf(dbuf *b, const char *fmt, ...);
void  db_xml_escape(dbuf *b, const char *s);   /* text and attribute safe */
char *db_take(dbuf *b);                         /* malloc'd string (never NULL unless OOM); b reset */
void  db_free(dbuf *b);

char *dav_strdup(const char *s);                /* NULL -> "" copy */
char *dav_strndup(const char *s, size_t n);
int   dav_seterr(dav_err *e, int code, long http, const char *fmt, ...);

/* ---- URLs: everything internal is absolute https://host[:port]/path ---- */
/* origin ("https://host[:port]") of an absolute URL, into o (cap bytes). */
void  dav_url_origin(const char *url, char *o, size_t cap);
/* resolve href (absolute URL, absolute path, or relative path) against base URL; malloc'd. */
char *dav_url_resolve(const char *base, const char *href);
/* path part of an absolute URL ("/" if none). */
const char *dav_url_path(const char *url);
/* same resource? compares origin + path, ignoring a trailing "/" and %-encoding case. */
int   dav_url_same(const char *a, const char *b);

void  dav_base64(const unsigned char *in, size_t n, dbuf *out);

/* ---- sign-in modules ---- */
typedef struct dav_resp dav_resp;
typedef struct dav_auth_ops {
  const char *name;
  int  (*start)(dav_auth *a, dav_prompt *out, dav_err *err);
  int  (*wait)(dav_auth *a, int *done, dav_err *err);
  int  (*sign)(dav_auth *a, dbuf *header_value, dav_err *err);  /* value of Authorization: */
  int  (*refresh)(dav_auth *a, dav_err *err);
  int  (*signout)(dav_auth *a, dav_err *err);
  void (*destroy)(dav_auth *a);
} dav_auth_ops;

struct dav_auth {
  const dav_auth_ops *ops;
  char *user;
  char *secret;
  char *server;            /* dav_auth_server(), or NULL */
  void *priv;
  int poll_seconds;
  void *curl;              /* CURL * for sign-in requests, made on first use */
  void (*log)(void *ctx, const char *line);
  void *logctx;
  void (*on_change)(void *ctx, dav_auth *a);
  void *changectx;
  char ua[160];
};
void dav_auth_changed(dav_auth *a);      /* the secret changed: tell the app */
int dav_auth_sign(dav_auth *a, dbuf *value, dav_err *err);
/* can this method renew its credentials (so a 401 is worth one refresh and retry)? */
int dav_auth_can_refresh(const dav_auth *a);
dav_auth *dav_auth_alloc(const dav_auth_ops *ops);
/* A sign-in request: POST an application/x-www-form-urlencoded body (or GET when form is NULL
 * and method is "GET"). authz: an Authorization value, or NULL. Fills r; the body is JSON. */
int dav_auth_http(dav_auth *a, const char *method, const char *url, const char *form,
                  const char *authz, const char *const *extra, dav_resp *r, dav_err *err);
/* append "&name=value" (form-encoded) to a form body */
void dav_form_add(dbuf *b, const char *name, const char *value);
void dav_secret_free(char *s);           /* wipe and free */
int  dav_auth_basic(dav_auth *a, dbuf *v, dav_err *err);   /* "Basic base64(user:secret)" */

/* ---- HTTP ---- */
struct dav_resp {
  long status;
  dbuf body;
  dbuf headers;       /* raw response headers of the final response */
  char *etag;         /* ETag header (with quotes, as sent), or NULL */
  char *location;     /* Location header, or NULL */
  char *dav;          /* DAV header, or NULL */
  char *url;          /* the URL the response came from (after redirects) */
};
void dav_resp_free(dav_resp *r);

enum { DAV_REQ_FOLLOW = 1 };   /* follow redirects (discovery only; auth is dropped off-host) */
/* One request. url: absolute. depth: NULL for none. extra: NULL-terminated "Name: value" list. */
int dav_request(dav_session *s, const char *method, const char *url, const char *depth,
                const char *content_type, const char *body, size_t blen,
                const char *const *extra, int flags, dav_resp *r, dav_err *err);
/* The request itself, shared by sessions and sign-in modules. curl: a CURL * to reuse.
 * authz: Authorization value or NULL. log may be NULL. */
int dav_http(void *curl, const char *ua, int timeout, void (*log)(void *, const char *), void *logctx,
             const char *method, const char *url, const char *depth, const char *content_type,
             const char *body, size_t blen, const char *authz, const char *const *extra,
             int flags, dav_resp *r, dav_err *err);
void dav_default_ua(char *ua, size_t cap);
/* maps a non-2xx status to DAV_EAUTH / DAV_ENOTFOUND / DAV_ECONFLICT / DAV_EHTTP. */
int dav_status_err(long status, const char *what, dav_err *err);

/* ---- JSON (sign-in replies) ---- */
enum { DAV_JSON_NULL, DAV_JSON_BOOL, DAV_JSON_NUMBER, DAV_JSON_STRING, DAV_JSON_ARRAY, DAV_JSON_OBJECT };
typedef struct dav_json {
  int type;
  char *key;          /* member name inside an object, else NULL */
  char *str;          /* STRING: decoded UTF-8; NUMBER: as written */
  double num;         /* NUMBER value; BOOL 1/0 */
  struct dav_json *kids, *next;
} dav_json;
dav_json   *dav_json_parse(const char *s, size_t n);   /* NULL if malformed */
void        dav_json_free(dav_json *v);
const dav_json *dav_json_get(const dav_json *obj, const char *key);
const char *dav_json_str(const dav_json *obj, const char *key);   /* NULL unless a string */
int         dav_json_num(const dav_json *obj, const char *key, double *out);   /* 0 if found */

/* ---- XML (expat, namespace-aware) ---- */
typedef struct dav_xnode {
  char *ns;           /* namespace URI ("DAV:", "urn:ietf:params:xml:ns:caldav", ...) */
  char *name;         /* local name */
  char *text;         /* character data directly inside (not trimmed) */
  size_t tlen;
  char **attrs;       /* "ns name", value pairs, NULL-terminated (expat form) */
  struct dav_xnode *kids, *next, *parent;
} dav_xnode;

#define NS_DAV    "DAV:"
#define NS_CALDAV "urn:ietf:params:xml:ns:caldav"
#define NS_CARD   "urn:ietf:params:xml:ns:carddav"
#define NS_CS     "http://calendarserver.org/ns/"
#define NS_APPLE  "http://apple.com/ns/ical/"

dav_xnode *dav_xml_parse(const char *s, size_t n, dav_err *err);
void       dav_xml_free(dav_xnode *x);
dav_xnode *dav_x_child(const dav_xnode *x, const char *ns, const char *name);
int        dav_x_is(const dav_xnode *x, const char *ns, const char *name);
/* trimmed text of x, malloc'd ("" if none) */
char      *dav_x_text(const dav_xnode *x);
/* first DAV:href inside x (any depth), resolved against base; malloc'd or NULL */
char      *dav_x_href(const dav_xnode *x, const char *base);

/* A multistatus response: its href and the <prop> of its 200 propstat (NULL if none). */
typedef struct dav_msresp {
  char *href;              /* absolute */
  long status;             /* <status> directly in <response> (deleted members in sync reports), else 0 */
  const dav_xnode *ok;     /* <prop> with status 200, or NULL */
  const dav_xnode *node;   /* the <response> element */
} dav_msresp;
/* Parses a 207 body into responses. *doc must be freed with dav_xml_free; *v with free(). */
int dav_multistatus(const char *body, size_t n, const char *base, dav_xnode **doc,
                    dav_msresp **v, int *nv, dav_err *err);
void dav_msresp_free(dav_msresp *v, int n);

/* ---- session ---- */
struct dav_session {
  char *url;               /* as configured, absolute with scheme */
  dav_auth *auth;
  void *curl;              /* CURL *, reused for keep-alive */
  char *principal[3];      /* by dav_kind */
  char *home[3];
  char *caps[3];
  void (*log)(void *ctx, const char *line);
  void *logctx;
  int timeout;
  char ua[160];
};

#endif
