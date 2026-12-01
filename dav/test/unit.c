/* libppcdav unit tests: no network. Built and run on every slice (make test). */
#include "../src/dav_internal.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static int fails, checks;
#define CHECK(c) do { checks++; if (!(c)) { fails++; printf("FAIL %s:%d: %s\n", __FILE__, __LINE__, #c); } } while (0)
#define CHECKS(a, b) do { const char *_a = (a), *_b = (b); checks++; \
  if (!_a || strcmp(_a, _b)) { fails++; printf("FAIL %s:%d: \"%s\" != \"%s\"\n", __FILE__, __LINE__, _a ? _a : "(null)", _b); } } while (0)

static void test_urls(void) {
  char o[256], *u;
  dav_url_origin("https://p146-caldav.icloud.com:443/123/calendars/", o, sizeof o); CHECKS(o, "https://p146-caldav.icloud.com");
  dav_url_origin("https://host:8443/x", o, sizeof o); CHECKS(o, "https://host:8443");
  dav_url_origin("https://host", o, sizeof o); CHECKS(o, "https://host");
  CHECKS(dav_url_path("https://host"), "/");
  CHECKS(dav_url_path("https://host/a/b/"), "/a/b/");
  u = dav_url_resolve("https://a.example/x/y/", "/remote.php/dav/"); CHECKS(u, "https://a.example/remote.php/dav/"); free(u);
  u = dav_url_resolve("https://a.example/x/y/", "https://p1.example:443/h/"); CHECKS(u, "https://p1.example/h/"); free(u);
  u = dav_url_resolve("https://a.example/x/y/", "z.ics"); CHECKS(u, "https://a.example/x/y/z.ics"); free(u);
  u = dav_url_resolve("https://a.example/x/y", "z.ics"); CHECKS(u, "https://a.example/x/z.ics"); free(u);
  u = dav_url_resolve("https://a.example/", "\n   /p/q/  \n"); CHECKS(u, "https://a.example/p/q/"); free(u);
  CHECK(dav_url_same("https://h/a/b", "https://h/a/b/"));
  CHECK(dav_url_same("https://H:443/a%40b/", "https://h/a@b"));
  CHECK(!dav_url_same("https://h/a/b", "https://h/a/c"));
  CHECK(!dav_url_same("https://h1/a", "https://h2/a"));
}

static void test_base64(void) {
  static const char *in[] = { "", "f", "fo", "foo", "foob", "fooba", "foobar", "user:pässword" };
  static const char *want[] = { "", "Zg==", "Zm8=", "Zm9v", "Zm9vYg==", "Zm9vYmE=", "Zm9vYmFy", "dXNlcjpww6Rzc3dvcmQ=" };
  int i;
  for (i = 0; i < 8; i++) { dbuf b = {0, 0, 0, 0}; dav_base64((const unsigned char *)in[i], strlen(in[i]), &b); db_put(&b, "", 0); CHECKS(b.p, want[i]); db_free(&b); }
}

static void test_auth(void) {
  dav_auth *a = dav_auth_password_new("alice", "s3cret pass"); dbuf v = {0, 0, 0, 0}; dav_prompt p; int done = 0;
  CHECK(a != NULL);
  CHECK(dav_auth_start(a, &p, NULL) == 0 && p.url[0] == 0);
  CHECK(dav_auth_wait(a, &done, NULL) == 0 && done == 1);
  CHECK(dav_auth_sign(a, &v, NULL) == 0); CHECKS(v.p, "Basic YWxpY2U6czNjcmV0IHBhc3M="); db_free(&v);
  CHECKS(dav_auth_method(a), "password"); CHECKS(dav_auth_user(a), "alice"); CHECKS(dav_auth_secret(a), "s3cret pass");
  CHECK(dav_auth_signout(a, NULL) == 0 && dav_auth_secret(a) == NULL);
  CHECK(dav_auth_sign(a, &v, NULL) == DAV_EAUTH); db_free(&v);
  dav_auth_free(a);
}

/* iCloud style: default namespace, whitespace around hrefs, absolute home on another host */
static const char ICLOUD[] =
  "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>\n<multistatus xmlns=\"DAV:\">\n"
  "<response xmlns=\"DAV:\">\n    <href>/1234567/principal/</href>\n  <propstat>\n <prop>\n"
  "  <calendar-home-set xmlns=\"urn:ietf:params:xml:ns:caldav\"><href xmlns=\"DAV:\">https://p146-caldav.icloud.com:443/1234567/calendars/</href></calendar-home-set>\n"
  "  <displayname xmlns=\"DAV:\">\nA Name\n</displayname>\n </prop>\n <status>HTTP/1.1 200 OK</status>\n </propstat>\n"
  "  <propstat><prop><dropbox-home-URL xmlns=\"http://calendarserver.org/ns/\"/></prop><status>HTTP/1.1 404 Not Found</status></propstat>\n"
  "</response>\n</multistatus>";
/* Nextcloud style: prefixed, several responses, a deleted-calendar and a 404 propstat first */
static const char NEXTCLOUD[] =
  "<?xml version=\"1.0\"?>\n<d:multistatus xmlns:d=\"DAV:\" xmlns:cal=\"urn:ietf:params:xml:ns:caldav\" xmlns:cs=\"http://calendarserver.org/ns/\">"
  "<d:response><d:href>/remote.php/dav/calendars/u/</d:href><d:propstat><d:prop><d:resourcetype><d:collection/></d:resourcetype></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>"
  "<d:response><d:href>/remote.php/dav/calendars/u/personal/</d:href>"
  "<d:propstat><d:prop><cal:calendar-description/></d:prop><d:status>HTTP/1.1 404 Not Found</d:status></d:propstat>"
  "<d:propstat><d:prop><d:resourcetype><d:collection/><cal:calendar/></d:resourcetype><d:displayname>Personal &amp; Work</d:displayname>"
  "<cs:getctag>http://sabre.io/ns/sync/7</cs:getctag></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>"
  "<d:response><d:href>/remote.php/dav/calendars/u/gone.ics</d:href><d:status>HTTP/1.1 404 Not Found</d:status></d:response>"
  "</d:multistatus>";

static void test_xml(void) {
  dav_xnode *doc; dav_msresp *v; int n; dav_err e; char *t;
  CHECK(dav_multistatus(ICLOUD, sizeof ICLOUD - 1, "https://caldav.icloud.com/x", &doc, &v, &n, &e) == 0);
  CHECK(n == 1);
  if (n == 1) {
    CHECKS(v[0].href, "https://caldav.icloud.com/1234567/principal/");
    CHECK(v[0].ok != NULL);
    t = dav_x_href(dav_x_child(v[0].ok, NS_CALDAV, "calendar-home-set"), "https://caldav.icloud.com/");
    CHECKS(t, "https://p146-caldav.icloud.com/1234567/calendars/"); free(t);
    t = dav_x_text(dav_x_child(v[0].ok, NS_DAV, "displayname")); CHECKS(t, "A Name"); free(t);
    CHECK(dav_x_child(v[0].ok, NS_CS, "dropbox-home-URL") == NULL);   /* it was in the 404 propstat */
  }
  dav_msresp_free(v, n); dav_xml_free(doc);

  CHECK(dav_multistatus(NEXTCLOUD, sizeof NEXTCLOUD - 1, "https://nc.example/remote.php/dav/calendars/u/", &doc, &v, &n, &e) == 0);
  CHECK(n == 3);
  if (n == 3) {
    CHECKS(v[1].href, "https://nc.example/remote.php/dav/calendars/u/personal/");
    t = dav_x_text(dav_x_child(v[1].ok, NS_DAV, "displayname")); CHECKS(t, "Personal & Work"); free(t);
    CHECK(dav_x_child(dav_x_child(v[1].ok, NS_DAV, "resourcetype"), NS_CALDAV, "calendar") != NULL);
    CHECK(v[2].status == 404 && v[2].ok == NULL);
  }
  dav_msresp_free(v, n); dav_xml_free(doc);

  /* broken and hostile input */
  { const char *t1 = "<d:multistatus xmlns:d=\"DAV:\"><d:response>", *t2 = "<html><body>Login</body></html>";
    CHECK(dav_multistatus(t1, strlen(t1), "https://h/", &doc, &v, &n, &e) == DAV_EPARSE);
    CHECK(dav_multistatus(t2, strlen(t2), "https://h/", &doc, &v, &n, &e) == DAV_EPARSE); }
  { /* billion laughs: expat refuses amplification */
    static const char bomb[] = "<?xml version=\"1.0\"?><!DOCTYPE m [<!ENTITY a \"aaaaaaaaaa\"><!ENTITY b \"&a;&a;&a;&a;&a;&a;&a;&a;&a;&a;\">"
      "<!ENTITY c \"&b;&b;&b;&b;&b;&b;&b;&b;&b;&b;\"><!ENTITY d \"&c;&c;&c;&c;&c;&c;&c;&c;&c;&c;\"><!ENTITY e \"&d;&d;&d;&d;&d;&d;&d;&d;&d;&d;\">"
      "<!ENTITY f \"&e;&e;&e;&e;&e;&e;&e;&e;&e;&e;\"><!ENTITY g \"&f;&f;&f;&f;&f;&f;&f;&f;&f;&f;\"><!ENTITY h \"&g;&g;&g;&g;&g;&g;&g;&g;&g;&g;\">]>"
      "<m xmlns=\"DAV:\">&h;</m>";
    CHECK(dav_xml_parse(bomb, sizeof bomb - 1, &e) == NULL); }
  { /* nesting limit */
    dbuf b = {0, 0, 0, 0}; int i;
    for (i = 0; i < 100; i++) db_puts(&b, "<a>");
    for (i = 0; i < 100; i++) db_puts(&b, "</a>");
    CHECK(dav_xml_parse(b.p, b.n, &e) == NULL && e.code == DAV_EPARSE); db_free(&b); }
}

static void test_json(void) {
  const char *doc = "\xEF\xBB\xBF { \"poll\": {\"token\": \"t\\/1\", \"endpoint\": \"https:\\/\\/h\\/p\"},"
                    " \"n\": -1.5e2, \"s\": \"3600\", \"ok\": true, \"no\": null, \"a\": [1, [2, {}], \"x\"],"
                    " \"u\": \"\\u00e9\\u20ac\\ud83d\\ude00\\n\" }";
  dav_json *j = dav_json_parse(doc, strlen(doc)); double d = 0;
  CHECK(j != NULL);
  CHECKS(dav_json_str(dav_json_get(j, "poll"), "token"), "t/1");
  CHECKS(dav_json_str(dav_json_get(j, "poll"), "endpoint"), "https://h/p");
  CHECK(!dav_json_num(j, "n", &d) && d == -150.0);
  CHECK(!dav_json_num(j, "s", &d) && d == 3600.0);          /* numeric string */
  CHECK(dav_json_num(j, "ok", &d) && dav_json_num(j, "missing", &d));
  CHECK(dav_json_get(j, "ok")->type == DAV_JSON_BOOL && dav_json_get(j, "ok")->num == 1);
  CHECK(dav_json_get(j, "no")->type == DAV_JSON_NULL && dav_json_str(j, "no") == NULL);
  CHECK(dav_json_get(j, "a")->type == DAV_JSON_ARRAY && dav_json_str(j, "a") == NULL);
  CHECKS(dav_json_str(j, "u"), "\xC3\xA9\xE2\x82\xAC\xF0\x9F\x98\x80\n");
  CHECK(dav_json_get(j, "n")->kids == NULL && dav_json_str(j, "missing") == NULL);
  dav_json_free(j);
  { const char *bad[] = { "", "{", "{\"a\":}", "{\"a\" 1}", "{\"a\":1,}", "[1,]", "\"x", "\"\\q\"", "01x",
                          "\"\\ud800\"", "\"\\udc00\"", "\"\\u0000\"", "{} {}", "tru", "1.", "-", "\"a\x01\"", NULL };
    int i; for (i = 0; bad[i]; i++) { dav_json *b = dav_json_parse(bad[i], strlen(bad[i])); CHECK(b == NULL); dav_json_free(b); } }
  { dbuf b = {0, 0, 0, 0}; int i; dav_json *x;               /* depth cap */
    for (i = 0; i < 40; i++) db_puts(&b, "[");
    for (i = 0; i < 40; i++) db_puts(&b, "]");
    CHECK(dav_json_parse(b.p, b.n) == NULL); b.n = 0;
    for (i = 0; i < 30; i++) db_puts(&b, "[");
    for (i = 0; i < 30; i++) db_puts(&b, "]");
    CHECK((x = dav_json_parse(b.p, b.n)) != NULL); dav_json_free(x); db_free(&b); }
  { dbuf f = {0, 0, 0, 0};
    dav_form_add(&f, "grant_type", "urn:ietf:params:oauth:grant-type:device_code");
    dav_form_add(&f, "scope", "openid dav~x&y=z/\xC3\xA9");
    CHECKS(f.p, "grant_type=urn%3Aietf%3Aparams%3Aoauth%3Agrant-type%3Adevice_code&scope=openid%20dav~x%26y%3Dz%2F%C3%A9");
    db_free(&f); }
}

#include "unit_card.c"

int main(void) {
  test_urls(); test_base64(); test_auth(); test_json(); test_xml(); test_card();
  printf("unit [%s]: %d checks, %d failed\n", PPC_SLICE, checks, fails);
  return fails != 0;
}
