#!/bin/sh
# Parse the endpoint export, never shell or TOML supplied by a profile. Both
# import formats pass through the same validation and canonical TOML writer.
# Usage: trusttunnel-profile.sh normalize|addresses|label FILE
case "$1" in normalize|addresses|label) ;; *) exit 2 ;; esac
[ -f "$2" ] && [ -r "$2" ] || exit 1
size=$(wc -c < "$2") || exit 1
[ "$size" -gt 0 ] && [ "$size" -le 65536 ] || exit 1
[ "$(LC_ALL=C tr -d '\000' < "$2" | wc -c)" -eq "$size" ] || exit 1
LC_ALL=C awk -v mode="$1" '
function bad() { failed=1; exit 1 }
function trim(s) { sub(/^[ \t]+/,"",s); sub(/[ \t]+$/,"",s); return s }
function utf8(s,   i,c,n,j,d,lo,hi) {
    for(i=1;i<=length(s);i++){
        c=ord[substr(s,i,1)]; if(c<128) continue
        if(c<194 || c>244) bad()
        n=(c<224?1:(c<240?2:3))
        lo=(c==224?160:(c==240?144:128)); hi=(c==237?159:(c==244?143:191))
        for(j=0;j<n;j++){
            if(++i>length(s)) bad()
            d=ord[substr(s,i,1)]; if(d<lo || d>hi) bad()
            lo=128; hi=191
        }
    }
    return s
}
function quote(s,   i,c,r) {
    r="\""
    for(i=1;i<=length(s);i++) { c=substr(s,i,1); if(c=="\\" || c=="\"") r=r "\\"; r=r c }
    return r "\""
}
function stringval(s,   i,c,r) {
    if(substr(s,1,1)!="\"") bad()
    r=""
    for(i=2;i<=length(s);i++) {
        c=substr(s,i,1)
        if(c=="\"") { rest=trim(substr(s,i+1)); return utf8(r) }
        if(c=="\\") { c=substr(s,++i,1); if(c!="\"" && c!="\\") bad() }
        if(c ~ /[[:cntrl:]]/) bad()
        r=r c
    }
    bad()
}
function hostname(h,   i,n,labels) {
    if(length(h)>253 || h !~ /^[a-zA-Z0-9][a-zA-Z0-9.-]*$/) return 0
    sub(/\.$/,"",h); n=split(h,labels,".")
    for(i=1;i<=n;i++) if(!length(labels[i]) || length(labels[i])>63 || labels[i] ~ /^-|-$/) return 0
    if(h ~ /^[0-9.]+$/) {
        if(n!=4) return 0
        for(i=1;i<=4;i++) if(labels[i]+0>255 || labels[i] ~ /^0[0-9]/) return 0
    }
    return 1
}
function ipv6(h,   i,n,parts,gaps) {
    if(h !~ /^\[[0-9A-Fa-f:]+\]$/) return 0
    h=substr(h,2,length(h)-2)
    if(h !~ /:/ || h ~ /:::/) return 0
    gaps=gsub(/::/,"@",h); if(gaps>1) return 0
    if(h ~ /^:|:$/) return 0
    gsub(/@/,":",h); sub(/^:/,"",h); sub(/:$/,"",h)
    n=split(h,parts,":")
    for(i=1;i<=n;i++) if(parts[i] !~ /^[0-9a-fA-F]+$/ || length(parts[i])>4) return 0
    return gaps?n<8:n==8
}
function address(s,   i,h,p,v6) {
    i=match(s,/:[0-9]+$/); if(!i) bad()
    h=substr(s,1,i-1); p=substr(s,i+1)
    v6=ipv6(h)
    if((!v6 && !hostname(h)) || length(p)>5 || p+0<1 || p+0>65535 || count>=32) bad()
    addr[++count]=h ":" (p+0)
    if(!v6) dial[++ndial]=addr[count]
}
function arrayval(k,s,   v) {
    s=trim(substr(s,2)); while(substr(s,1,1)!="]") {
        v=stringval(s); if(k=="addresses") address(v)
        s=rest; if(substr(s,1,1)=="]") break
        if(substr(s,1,1)!=",") bad()
        s=trim(substr(s,2))
    }
    if(trim(substr(s,2)) !~ /^(#.*)?$/) bad()
}
function boolbyte(i,l) { if(l!=1 || b[i]>1) bad(); return b[i]?"true":"false" }
function number(end,   bytes,v,i) {
    if(pos>end) bad()
    bytes=pow2[int(b[pos]/64)]; v=b[pos++]%64
    if(pos+bytes-2>end) bad()
    for(i=1;i<bytes;i++) { v=v*256+b[pos++]; if(v>2147483647) bad() }
    return v
}
function bytestr(i,l,   r,c) {
    r=""; while(l-->0){c=b[i++]; if(c<32 || c==127) bad(); r=r sprintf("%c",c)}
    return utf8(r)
}
function derchain(start,end,   i,k,n,l,p,j,v,t,s) {
    if(start>end) bad()
    while(start<=end) {
        i=start; if(b[i++]!=48 || i>end) bad()
        l=b[i++]; if(l>=128) {
            n=l-128; if(n<1 || n>3 || i+n-1>end || b[i]==0) bad()
            l=0; for(k=0;k<n;k++) l=l*256+b[i++]
        }
        if(l<1 || i+l-1>end) bad()
        p=i+l; s=""
        for(j=start;j<p;j+=3) {
            v=b[j]*65536+(j+1<p?b[j+1]*256:0)+(j+2<p?b[j+2]:0)
            s=s substr(alphabet,int(v/262144)+1,1) substr(alphabet,int(v/4096)%64+1,1) (j+1<p?substr(alphabet,int(v/64)%64+1,1):"=") (j+2<p?substr(alphabet,v%64+1,1):"=")
        }
        pem=pem "-----BEGIN CERTIFICATE-----\n"
        for(j=1;j<=length(s);j+=64) pem=pem substr(s,j,64) "\n"
        pem=pem "-----END CERTIFICATE-----\n"; start=p
    }
}
function deeplink(s,   i,v,bits,n,tag,l,last,k,val,j) {
    if(s !~ /^[A-Za-z0-9_-]+$/ || length(s)%4==1) bad()
    gsub(/-/,"+",s); gsub(/_/,"/",s)
    for(i=1;i<=length(s);i++) {
        v=v*64+index(alphabet,substr(s,i,1))-1; bits+=6
        if(bits>=8){ bits-=8; b[++n]=int(v/pow2[bits]); v%=pow2[bits] }
    }
    if(v!=0) bad()
    pos=1
    while(pos<=n) {
        tag=number(n); l=number(n); last=pos+l-1; if(last>n) bad()
        k=tagname[tag]
        if(k!="" && tag!=2 && seen[k]++) bad()
        if(tag==0){ if(number(last)>2 || pos!=last+1) bad() }
        else if(tag==2) address(bytestr(pos,l))
        else if(tag==4 || tag==7 || tag==10) field[k]=boolbyte(pos,l)
        else if(tag==8) derchain(pos,last)
        else if(tag==9){ if(l!=1 || b[pos]!=1) bad(); field[k]="http2" }
        else if(tag==16){ if(l!=1 || b[pos]>6) bad(); field[k]=tls[b[pos]+1] }
        else if(tag==13){ while(pos<=last){ j=number(last); if(j>last-pos+1) bad(); bytestr(pos,j); pos+=j } }
        else if(tag==14){ if(bytestr(pos,l) !~ /^https:\/\//) bad() }
        else if(k!="") field[k]=bytestr(pos,l)
        pos=last+1
    }
}
BEGIN {
    for(i=128;i<256;i++) ord[sprintf("%c",i)]=i
    pow2[0]=1; for(i=1;i<=7;i++) pow2[i]=2*pow2[i-1]
    alphabet="ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
    split("version hostname addresses custom_sni has_ipv6 username password skip_verification certificate upstream_protocol anti_dpi client_random name dns_upstreams subscription_url client_random_auth_key tls_profile",keys," ")
    for(i in keys) {tagname[i-1]=keys[i]; allowed[keys[i]]=1}
    split("chrome chrome_canary safari firefox okhttp openssl boringssl",tls," ")
}
{
    sub(/\r$/,""); line=trim($0)
    if(inpem) {
        if(line=="\"\"\""){ if(inblock || pem=="") bad(); inpem=0; next }
        if(line=="-----BEGIN CERTIFICATE-----" && !inblock) { inblock=1; pemdata=0 }
        else if(line=="-----END CERTIFICATE-----" && inblock && pemdata) inblock=0
        else if(inblock && line ~ /^[A-Za-z0-9+\/]+={0,2}$/) pemdata=1
        else bad()
        pem=pem line "\n"; next
    }
    if(line=="" || line ~ /^#/) next
    if(link) bad()
    if(substr(line,1,6)=="tt://?"){ if(entries++) bad(); link=1; deeplink(substr(line,7)); next }
    entries++; p=index(line,"="); if(!p) bad()
    k=trim(substr(line,1,p-1)); v=trim(substr(line,p+1))
    if(k=="client_random_prefix") k="client_random"
    if(!allowed[k] || k=="version" || seen[k]++) bad()
    if(k=="certificate" && v=="\"\"\""){inpem=1; next}
    if(k=="addresses" || k=="dns_upstreams") {
        if(substr(v,1,1)!="[") bad()
        while(v !~ /\][ \t]*(#.*)?$/){ if(getline<=0) bad(); sub(/\r$/,""); v=v " " trim($0) }
        arrayval(k,v); next
    }
    if(k=="has_ipv6" || k=="skip_verification" || k=="anti_dpi"){
        sub(/[ \t]*#.*/,"",v); if(v!="true" && v!="false") bad(); field[k]=v; next
    }
    field[k]=stringval(v); if(rest !~ /^(#.*)?$/) bad()
}
END {
    if(failed || inpem || !ndial || !hostname(field["hostname"]) || field["username"]=="" || field["password"]=="") exit 1
    if(field["custom_sni"]!="" && !hostname(field["custom_sni"])) exit 1
    if(field["skip_verification"]=="true" || (field["upstream_protocol"]!="" && field["upstream_protocol"]!="http2") || field["certificate"]!="") exit 1
    if(field["client_random"]!="" && field["client_random"] !~ /^[[:xdigit:]]+(\/[[:xdigit:]]+)?$/) exit 1
    if(field["client_random_auth_key"]!="" && field["client_random_auth_key"] !~ /^[[:xdigit:]]+$/) exit 1
    if(field["tls_profile"]!="" && field["tls_profile"] !~ /^(chrome|chrome_canary|safari|firefox|okhttp|openssl|boringssl)$/) exit 1
    # OpenSSL reads one certificate per invocation. Check every block before
    # producing any output, including chains decoded from a static link.
    if(pem!="") {
        verifier="openssl x509 -noout >/dev/null 2>&1"
        ncert=split(pem,certs,"-----END CERTIFICATE-----\n")
        for(i=1;i<ncert;i++) {
            print certs[i] "-----END CERTIFICATE-----" | verifier
            if(close(verifier)!=0) exit 1
        }
    }
    if(mode=="addresses"){ for(i=1;i<=ndial;i++) print dial[i]; exit }
    if(mode=="label"){ print (field["name"]!=""?field["name"]:field["hostname"]); exit }
    print "hostname = " quote(field["hostname"])
    printf "addresses = ["; for(i=1;i<=count;i++) printf "%s%s",(i>1?", ":""),quote(addr[i]); print "]"
    split("username password custom_sni client_random client_random_auth_key tls_profile name",out," ")
    for(i=1;i<=7;i++){k=out[i]; if(field[k]!="") print k " = " quote(field[k])}
    if(pem!="") printf "certificate = \"\"\"\n%s\"\"\"\n",pem
    print "skip_verification = false"; print "upstream_protocol = \"http2\""
    print "has_ipv6 = " (field["has_ipv6"]=="false"?"false":"true")
    print "anti_dpi = " (field["anti_dpi"]=="true"?"true":"false")
}' "$2"
