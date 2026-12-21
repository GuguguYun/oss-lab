#!/bin/bash
# Install slapd with the sudo schema and bulk-load the generated LDIF.
# usage (as root): sudo-ldap-setup.sh <sudo source dir> <data dir>
set -euo pipefail
src=$1 data=$2

debconf-set-selections <<'EOF'
slapd slapd/no_configuration boolean false
slapd slapd/domain string example.com
slapd shared/organization string Example
slapd slapd/password1 password secret
slapd slapd/password2 password secret
slapd slapd/purge_database boolean true
slapd slapd/move_old_database boolean true
EOF
DEBIAN_FRONTEND=noninteractive apt-get install -y -q slapd ldap-utils >/dev/null
ldap() { "$@" -Q -Y EXTERNAL -H ldapi:///; }

ldap ldapadd -f "$src/docs/schema.olcSudo" >/dev/null
db=$(ldap ldapsearch -LLL -b cn=config '(objectClass=olcMdbConfig)' dn | sed -n 's/^dn: //p')
[ -n "$db" ] || { echo 'no mdb database in cn=config' >&2; exit 1; }
echo "database: $db"
ldap ldapmodify >/dev/null <<EOF
dn: $db
changetype: modify
add: olcDbIndex
olcDbIndex: sudoUser eq,sub
-
replace: olcSizeLimit
olcSizeLimit: unlimited
-
replace: olcTimeLimit
olcTimeLimit: unlimited
-
replace: olcDbMaxSize
olcDbMaxSize: 17179869184

dn: olcDatabase={-1}frontend,cn=config
changetype: modify
replace: olcSizeLimit
olcSizeLimit: unlimited
EOF
ldap ldapsearch -LLL -b cn=config '(objectClass=olcSchemaConfig)' cn | sed -n 's/^cn: //p' | tr '\n' ' '
echo

systemctl stop slapd
/usr/bin/time -f 'slapadd: %e s, %M KB' slapadd -q -F /etc/ldap/slapd.d -b dc=example,dc=com -l "$data/data.ldif"
chown -R openldap:openldap /var/lib/ldap
systemctl start slapd
for i in $(seq 1 30); do ldapsearch -x -H ldap://127.0.0.1/ -b '' -s base >/dev/null 2>&1 && break; sleep 1; done
ldapsearch -x -H ldap://127.0.0.1/ -b dc=example,dc=com -LLL '(objectClass=sudoRole)' dn | grep -c '^dn:' |
  sed 's/^/sudoRole entries: /'
# Does this schema let sudo's netgroup_base lookups match?  RFC 2307
# nisNetgroupTriple has no EQUALITY rule in OpenLDAP's nis schema.
echo "nisNetgroupTriple=(,ldapu,) matches: $(ldapsearch -x -H ldap://127.0.0.1/ -b ou=netgroup,dc=example,dc=com -LLL '(nisNetgroupTriple=\28,ldapu,\29)' dn 2>&1 | grep -c '^dn:' || true)"
