#!/bin/sh
# Init container of the web pod (zabbix-web-nginx-pgsql image). nginx, php-fpm and the frontend
# write their configuration at start, so the pod gives them emptyDirs: copy the image's files
# there. Then limit PHP-FPM's /status page (pool and process details) to the pod's loopback; the
# image serves it to anyone. /ping stays open for the probes.
set -eu
cp -R /etc/nginx/. /work/nginx/
cp -R /etc/php85/. /work/php/
cp -R /etc/zabbix/. /work/zabbix/

conf=/work/nginx/includes/server-common.conf
grep -q '^location ~ \^/(status|ping)\$ {$' "$conf" || {
    echo "web-config: $conf has no 'location ~ ^/(status|ping)\$' block: cannot restrict /status" >&2
    exit 1
}
awk '
/^location ~ \^\/\(status\|ping\)\$ \{$/ {
    print "location = /status {"
    print "    access_log off;"
    print "    allow 127.0.0.1;"
    print "    allow ::1;"
    print "    deny all;"
    print "    fastcgi_pass                    unix:/tmp/php-fpm.sock;"
    print "    fastcgi_param  SCRIPT_FILENAME  $webroot$fastcgi_script_name;"
    print "    include fastcgi_params;"
    print "}"
    print ""
}
{ print }
' "$conf" > "$conf.new"
mv "$conf.new" "$conf"
echo "web-config: configuration copied, /status limited to localhost"
