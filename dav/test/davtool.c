/* davtool: drive libppcdav against a real account (live tests, and by hand).
 *   davtool -c account.conf [-v] discover          principal + homes for CalDAV and CardDAV
 *   davtool -c account.conf [-v] list [caldav|carddav]
 *   davtool -c account.conf roundtrip caldav|carddav   read-only: fetch every object, parse, write,
 *                                                     compare; prints counts only
 *   davtool [-v] signin-nextcloud <server>          live Login Flow v2: prints the link to open
 *                                                     (any device), waits, lists the account's
 *                                                     collections with the new app password,
 *                                                     then signs out and checks it was revoked
 * account.conf: url= user= password= (mode 600, never in a repo). */
#include "ppcdav.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <time.h>

static char url[512], user[256], pass[256];
static void readconf(const char *f) {
  char l[700]; FILE *fp = fopen(f, "r");
  if (!fp) { perror(f); exit(2); }
  while (fgets(l, sizeof l, fp)) {
    char *v = strchr(l, '='); size_t n;
    if (!v) continue; *v++ = 0; n = strlen(v); while (n && (v[n-1] == '\n' || v[n-1] == '\r')) v[--n] = 0;
    if (!strcmp(l, "url")) snprintf(url, sizeof url, "%s", v);
    else if (!strcmp(l, "user")) snprintf(user, sizeof user, "%s", v);
    else if (!strcmp(l, "password")) snprintf(pass, sizeof pass, "%s", v);
  }
  fclose(fp);
}
static void logline(void *ctx, const char *l) { (void)ctx; fprintf(stderr, "  %s\n", l); }

/* Login Flow v2 end to end. Never prints the app password. Keep the terminal session open
 * while it waits (on Leopard a process orphaned by its ssh session loses DNS). */
static int signin_nextcloud(const char *server, int verbose) {
  dav_auth *a = dav_auth_nextcloud_new(server); dav_prompt p; dav_err e; int done = 0, rc, k, ok = 1;
  time_t t0; dav_session *s; char user[256], pw[256];
  memset(&e, 0, sizeof e);
  if (!a) { printf("FAIL not a usable server address\n"); return 1; }
  if (verbose) dav_auth_set_log(a, logline, NULL);
  if (dav_auth_start(a, &p, &e)) { printf("FAIL start: %s\n", e.msg); dav_auth_free(a); return 1; }
  printf("Open this link on any device and grant access (good for %d min):\n  %s\n", p.expires_in / 60, p.url);
  fflush(stdout);
  t0 = time(NULL);
  do { sleep((unsigned)dav_auth_poll_seconds(a)); rc = dav_auth_wait(a, &done, &e); } while (!rc && !done);
  if (rc) { printf("FAIL waiting: %s (%s)\n", e.msg, dav_strerror(rc)); dav_auth_free(a); return 1; }
  printf("granted after %ld s: method=%s user=%s app password %lu chars (not shown)\n",
         (long)(time(NULL) - t0), dav_auth_method(a), dav_auth_user(a), (unsigned long)strlen(dav_auth_secret(a)));
  snprintf(user, sizeof user, "%s", dav_auth_user(a)); snprintf(pw, sizeof pw, "%s", dav_auth_secret(a));
  if (!(s = dav_session_new(dav_auth_server(a), a, &e))) { printf("FAIL session: %s\n", e.msg); return 1; }
  if (verbose) dav_session_set_log(s, logline, NULL);
  for (k = DAV_CALDAV; k <= DAV_CARDDAV; k++) {
    const char *kn = k == DAV_CALDAV ? "caldav" : "carddav"; dav_collection *v; int n;
    if (dav_discover(s, (dav_kind)k, &e) || dav_list_collections(s, (dav_kind)k, &v, &n, &e)) {
      printf("%s: FAIL %s\n", kn, e.msg); ok = 0; continue;
    }
    printf("%s: %d collections with the new app password\n", kn, n);
    dav_collections_free(v, n);
  }
  /* sign out through the session's sign-in, then prove the password is dead on the server */
  { dav_session *s2; dav_auth *old;
    if (dav_auth_signout(a, &e))       /* the session owns a, but it stays ours to use until freed */ { printf("FAIL signout: %s\n", e.msg); ok = 0; }
    else printf("signed out: app password revoked on the server\n");
    old = dav_auth_password_new(user, pw);
    memset(pw, 0, sizeof pw);
    s2 = dav_session_new(dav_auth_server(a), old, &e);
    rc = s2 ? dav_discover(s2, DAV_CALDAV, &e) : -1;
    if (rc == DAV_EAUTH) printf("check: the old app password is refused now (%ld)\n", e.http);
    else { printf("FAIL the old app password still works (rc=%d)\n", rc); ok = 0; }
    dav_session_free(s2); }
  dav_session_free(s);
  printf("%s\n", ok ? "PASS signin-nextcloud" : "FAIL signin-nextcloud");
  return ok ? 0 : 1;
}

int main(int argc, char **argv) {
  const char *conf = NULL, *cmd; int c, verbose = 0, rc = 0, k; dav_err e; dav_session *s;
  while ((c = getopt(argc, argv, "c:v")) != -1) switch (c) {
    case 'c': conf = optarg; break;
    case 'v': verbose = 1; break;
    default: return 2;
  }
  if (optind + 1 < argc && !strcmp(argv[optind], "signin-nextcloud")) return signin_nextcloud(argv[optind + 1], verbose);
  if (!conf || optind >= argc) { fprintf(stderr, "usage: davtool -c account.conf [-v] discover|list [caldav|carddav]\n"); return 2; }
  cmd = argv[optind];
  readconf(conf);
  if (!url[0]) snprintf(url, sizeof url, "https://caldav.icloud.com");
  memset(&e, 0, sizeof e);
  s = dav_session_new(url, dav_auth_password_new(user, pass), &e);
  memset(pass, 0, sizeof pass);
  if (!s) { printf("FAIL session: %s\n", e.msg); return 1; }
  if (verbose) dav_session_set_log(s, logline, NULL);
  for (k = DAV_CALDAV; k <= DAV_CARDDAV; k++) {
    const char *kn = k == DAV_CALDAV ? "caldav" : "carddav";
    if (!strcmp(cmd, "list") && optind + 1 < argc && strcmp(argv[optind + 1], kn)) continue;
    if (dav_discover(s, (dav_kind)k, &e)) { printf("%s: discover FAIL: %s (%s)\n", kn, e.msg, dav_strerror(e.code)); rc = 1; continue; }
    printf("%s: principal %s\n%s: home %s\n", kn, dav_principal(s, (dav_kind)k), kn, dav_home(s, (dav_kind)k));
    printf("%s: capabilities %s\n", kn, dav_capabilities(s, (dav_kind)k) ? dav_capabilities(s, (dav_kind)k) : "(none)");
    if (!strcmp(cmd, "roundtrip")) {
      dav_collection *v; int n, i, tot = 0, okc = 0, stable = 0, bad = 0, folded = 0;
      if (optind + 1 < argc && strcmp(argv[optind + 1], kn)) { continue; }
      if (dav_list_collections(s, (dav_kind)k, &v, &n, &e)) { printf("%s: list FAIL: %s\n", kn, e.msg); rc = 1; continue; }
      for (i = 0; i < n; i++) {
        dav_changes ch; dav_object *ob; int nob, j; const char **hs;
        if (dav_changes_since(s, v[i].href, NULL, &ch, &e)) { printf("  collection %d: changes FAIL: %s\n", i, e.msg); rc = 1; continue; }
        hs = malloc(sizeof *hs * (ch.n + 1));
        for (j = 0; j < ch.n; j++) hs[j] = ch.v[j].href;
        if (dav_fetch(s, (dav_kind)k, v[i].href, hs, ch.n, &ob, &nob, &e)) { printf("  collection %d: fetch FAIL: %s\n", i, e.msg); rc = 1; }
        else {
          for (j = 0; j < nob; j++) {
            dav_comp *c = dav_card_parse(ob[j].data, ob[j].len, &e); char *w, *w2; size_t wl, wl2; dav_comp *c2;
            tot++;
            if (!c) { bad++; printf("  parse FAIL in collection %d: %s\n", i, e.msg); continue; }
            w = dav_card_write(c, &wl);
            if (dav_card_same(ob[j].data, ob[j].len, w, wl) == 1) okc++;
            else printf("  roundtrip differs in collection %d (object %d)\n", i, j);
            c2 = dav_card_parse(w, wl, NULL); w2 = dav_card_write(c2, &wl2);
            if (w2 && wl == wl2 && !memcmp(w, w2, wl)) stable++;
            if (strstr(ob[j].data, "\n ") || strstr(ob[j].data, "\n\t")) folded++;
            free(w); free(w2); dav_comp_free(c); dav_comp_free(c2);
          }
          dav_objects_free(ob, nob);
        }
        free(hs); dav_changes_free(&ch);
      }
      printf("%s: %d collections, %d objects (%d with folded lines): %d same after write, %d stable, %d unparsable\n",
             kn, n, tot, folded, okc, stable, bad);
      if (okc != tot || stable != tot) rc = 1;
      dav_collections_free(v, n);
      continue;
    }
    if (!strcmp(cmd, "list")) {
      dav_collection *v; int n, i;
      if (dav_list_collections(s, (dav_kind)k, &v, &n, &e)) { printf("%s: list FAIL: %s\n", kn, e.msg); rc = 1; continue; }
      printf("%s: %d collections\n", kn, n);
      for (i = 0; i < n; i++)
        printf("  %s | name=\"%s\" color=%s comps=%u ro=%d ctag=%s token=%s\n", v[i].href, v[i].name, v[i].color[0] ? v[i].color : "-",
               v[i].comps, v[i].read_only, v[i].ctag[0] ? "yes" : "no", v[i].sync_token[0] ? "yes" : "no");
      dav_collections_free(v, n);
    }
  }
  dav_session_free(s);
  return rc;
}
