#!/bin/sh
# The router owns the SOCKS listener, log and unsupported geo match entries.
xp_get() { jsonfilter -i "$1" -e "$2" 2>/dev/null; }
xp_read() { printf '%s\n' "$1" | jsonfilter -e "$2" 2>/dev/null || :; }

xp_scan() {
    _xps_program=$1; shift
    LC_ALL=C awk "$@" '
    { text=text $0 "\n" }
    function part(a,b) { return substr(text,start[a],finish[b]-start[a]+1) }
    function value_end(a, b) {
        if(closing[a]) return closing[a]
        b=a+1
        while(b<=n && level[b]==level[a] && token[b]!="," && token[b]!="}" && token[b]!="]") b++
        return b-1
    }
    function scan(    i,j,q,c,depth,bytes) {
        depth=0; n=0; others=""
        bytes=length(text)
        for(i=1;i<=bytes;i++) {
            c=substr(text,i,1)
            if(c ~ /[ \t\r\n]/) continue
            start[++n]=i; level[n]=depth
            if(c=="\"") {
                for(j=i+1;j<=bytes;j++) {
                    q=substr(text,j,1)
                    if(q=="\\") j++
                    else if(q=="\"") break
                }
                token[n]=substr(text,i,j-i+1); i=j
            } else {
                token[n]=c
                if(c=="{" || c=="[") open_at[++depth]=n
                if(c=="}" || c=="]") { closing[open_at[depth]]=n; depth-- }
            }
            finish[n]=i
        }
    }
    function key_at(i, k) {
        k=tolower(token[i])
        gsub(/ſ|\\u017[fF]/,"s",k)
        gsub(/K|\\u212[aA]/,"k",k)
        return k
    }
    function unsafe_out(k) { return k ~ /^"(reverse|masterkeylog|redirect)"$/ }
    '"$_xps_program"
}

# Deliberately narrower than !xp_pool: even ONE extra outbound, custom
# routing/DNS, a chain or an ambiguous key must keep its original runtime.
# Preserve raw values (including numeric IDs) and replace only the outer tag.
xp_batch_outbound() {   # id, address destination, [WAN interface and IPv4]; profile on stdin
    xp_scan '
    END {
        scan()
        if (token[1]!="{" || closing[1]!=n) exit 1
        for (i=2;i<n;i=last+2) {
            k=key_at(i); last=value_end(i+2)
            if (last<i+2 || token[i+1]!=":" || seen[k]++) exit 1
            if (k=="\"outbounds\"") {
                a=i+3; b=closing[a]
                if (token[a-1]!="[" || token[a]!="{" || b!=last-1) exit 1
            } else if (k!~/^"(log|inbounds|remarks)"$/) exit 1
        }
        if (!b) exit 1
        for (i=2;i<n;i++) if (token[i+1]==":") {
            k=key_at(i)
            if (k=="\"address\"" && i>a && i<b) {
                if (host || token[i+2] !~ /^"[a-zA-Z0-9._-]+"$/) exit 1
                host=substr(token[i+2],2,length(token[i+2])-2)
                if (host ~ /^[0-9.]+$/) {
                    if (split(host,octet,".")!=4) exit 1
                    for(j=1;j<=4;j++) if(octet[j]!~/^(0|[1-9][0-9]*)$/ || octet[j]>255) exit 1
                }
            }
            if (index(k,"\\") || unsafe_out(k) || k ~ /^"(dialerproxy|proxysettings|balancers|sniffing|detour|sockoptproxy|finalmask)"$/) exit 1
        }
        for (i=a+1;i<b;i=last+2) {
            k=key_at(i); last=value_end(i+2)
            if (last<i+2 || token[i+1]!=":" || fields[k]++) exit 1
            if (k=="\"protocol\"") proto=tolower(token[i+2])
            if (dev!="" && (k=="\"sendthrough\"" || k=="\"sockopt\"")) exit 1
            if (dev!="" && k=="\"streamsettings\"") {
                if (token[i+2]!="{" || closing[i+2]!=last) exit 1
                out=out ",\"streamSettings\":{\"sockopt\":{\"interface\":\"" dev "\"}," substr(text,start[i+2]+1,finish[last]-start[i+2])
            } else if (k!="\"tag\"") out=out "," part(i,last)
        }
        if (!host || proto !~ /^"(vless|vmess|trojan|shadowsocks|http|socks)"$/) exit 1
        print host > target
        if (dev!="") {
            if (dev !~ /^[A-Za-z0-9_.-]+$/ || src !~ /^[0-9.]+$/ || !fields["\"streamsettings\""]) exit 1
            out=out ",\"sendThrough\":\"" src "\""
        }
        print "{\"tag\":\"out" id "\"" out "}"
    }' -v id="$1" -v target="$2" -v dev="${3-}" -v src="${4-}"
}

# Fold only keys at the object boundary being read. Preserve the raw JSON
# value until its type is known (jsonfilter prints strings without quotes).
xp_object() {
    printf '%s\n' "$1" | xp_scan '
    END {
        scan()
        if(token[1]!="{") exit
        for(i=2;i<n;i=last+2) {
            last=value_end(i+2)
            key=key_at(i)
            fields[key]=((key=="\"address\"" || key=="\"endpoint\"") && token[i+2]!~/^"/ ? "null" : part(i+2,last))
        }
        sep="{"
        for(key in fields) { printf "%s%s:%s",sep,key,fields[key]; sep="," }
        if(sep=="{") printf "{"
        print "}"
    }'
}

# Xray builds every outbound, including the backups in a provider pool.
XP_HTTP_REMOVED='^(http|h2|h3)$'
xp_h2_reason() { printf '%s\n' 'Сервер использует транспорт HTTP/2 — в Xray 26 его больше нет. Попросите у провайдера ссылку с XHTTP или WebSocket.'; }
xp_transport_unsupported() { printf '%s\n' "$1" | LC_ALL=C grep -iqE "$XP_HTTP_REMOVED"; }
# Xray's import test handles duplicate keys and case-merged objects outside this verdict.
xp_file_unsupported_transport() {
    [ -s "$1" ] || return 1
    xp_stream_scan < "$1"
}

# Link imports have no engine test. Accept only one JSON object, using the same
# outbound key policy and download stream walk as a complete profile.
# In its awk program:
# - RawMessage distinguishes omitted extra from explicit null.
# - jsonfilter expands escaped DEL in both keys and values.
# - jsonfilter prints a string without quotes. Its array wrapper keeps the type.
# - Some JSON readers serialize NaN and Infinity unquoted, even for an exponent overflow.
xp_stream_scan() {
    xp_scan '
    function folded(s,    i,j,d,v,c,out) {
        s=substr(s,2,length(s)-2)
        for(i=1;i<=length(s);i++) {
            c=substr(s,i,1)
            if(c=="\\") {
                if(substr(s,i+1,1)=="u") {
                    v=0
                    for(j=i+2;j<=i+5;j++) {
                        d=index("0123456789abcdef",tolower(substr(s,j,1)))
                        if(!d) break
                        v=v*16+d-1
                    }
                    if(j==i+6 && v>0 && v<128) { out=out sprintf("%c",v); i+=5; continue }
                    if(j==i+6 && (v==383 || v==8490)) { out=out (v==383 ? "s" : "k"); i+=5; continue }
                }
                c=c substr(s,++i,1)
            }
            out=out c
        }
        out=tolower(out); gsub(/ſ/,"s",out); gsub(/K/,"k",out)
        return out
    }
    function field(a,key,    i,v) {
        if(token[a]!="{") return 0
        for(i=a+1;i<closing[a];i=value_end(i+2)+2)
            if(token[i+1]==":" && folded(token[i])==key) v=i+2
        return v
    }
    function removed(s,    t,x,e) {
        while(token[s]=="{") {
            t=field(s,"method")
            if(token[t]!~/^"/) t=field(s,"network")
            if(token[t]~/^"/ && folded(token[t]) ~ http_removed) return 1
            x=field(s,"xhttpsettings")
            if(token[x]!="{") x=field(s,"splithttpsettings")
            e=field(x,"extra")
            s=field(e ? e : x,"downloadsettings")
        }
        return 0
    }
    END {
        scan()
        if(mode=="extra") {
            if(index(text,sprintf("%c",127))) exit 1
            if(token[1]!="[" || closing[1]!=n || token[2]!="{" || closing[2]!=n-1) exit 1
            for(i=3;i<n;i++) {
                if(level[i]>17 || token[i]=="N" || token[i]=="I") exit 1
                if(token[i+1]!=":") continue
                k=key_at(i)
                if(index(k,"\\") || unsafe_out(k)) exit 1
            }
            if(removed(field(2,"downloadsettings"))) print "h2"
            else print part(2,n-1)
            exit
        }
        a=field(1,"outbounds")
        if(token[a]=="[") for(i=a+1;i<closing[a];i=value_end(i)+2)
            if(removed(field(i,"streamsettings"))) exit 0
        exit 1
    }' -v http_removed="$XP_HTTP_REMOVED" -v mode="${1:-}"
}

# jsonfilter parses JSON first and expands escaped field names.
xp_geo_reason() { printf '%s\n' 'Для этого профиля нужны геофайлы, которых нет на роутере.'; }
# In its awk program:
# - Strip whole members at any depth, including nested users and download streams.
#   A clean profile needs no second scan. Do not mix removals with geo status.
# - Go accepts the same list as a comma-separated JSON string.
# - A non-null sourceIP suppresses source. Xray parses both
#   domain aliases, then domains replaces domain when present.
# - Dropping the whole rule must not send its traffic to
#   a different handler. A balancer is not a fixed tag.
# - Xray falls back to expectIPs when expectedIPs is empty.
#   Clearing a formerly nonempty preferred field must not enable its alias.
# - A DNS server or an outbound rule without its former scope can match everything.
# - With no servers Xray silently supplies the system resolver.
# - A privileged WireGuard client would otherwise create a kernel TUN
#   controlled by the profile. Keep packet handling inside the proxy.
# - The engine would use this configuration to download assets to flash.
# - Routing still needs the selected listener tag and sniffing.
# - A stable rewrite avoids churning sync-mounted flash.
xp_sanitize_base() {   # <owned error path> [SOCKS port] [emit geo status] [test log level]; JSON on stdin
    xp_scan '
    function clean_outbounds(    i,end,j,last,k,cut,doc) {
        for(i=2;i<n;i=end+2) {
            end=value_end(i+2)
            if(key_at(i)!="\"outbounds\"") continue
            for(j=i+3;j<end;j++) {
                if(token[j+1]!=":") continue
                k=key_at(j)
                if(index(k,"\\")) exit 1
                if(!unsafe_out(k)) continue
                last=value_end(j+2)
                while(token[last+1]=="," && unsafe_out(key_at(last+2))) last=value_end(last+4)
                if(token[last+1]==",") last++
                else if(token[j-1]==",") j--
                doc=doc substr(text,cut+1,start[j]-cut-1)
                cut=finish[last]
                j=last
            }
        }
        if(cut) {
            text=doc substr(text,cut+1)
            for(i in closing) delete closing[i]
            scan()
        }
    }
    function geo_field(a,key,    i,v) {
        if(token[a]!="{") return 0
        for(i=a+1;i<closing[a];i=value_end(i+2)+2)
            if(key_at(i)==key) v=i+2
        return v
    }
    function geo_ref(s) {
        sub(/^([[:space:]]|\\[trnf])+/, "", s)
        return tolower(s) ~ /^!*(geo(site|ip)|ext(-ip|-domain|-site)?):/
    }
    function geo_match(a,b,    i,last,s,keep,before,count,items) {
        before=geo
        if(token[a]=="[") {
            for(i=a+1;i<b;i=last+2) {
                last=value_end(i)
                s=part(i,last)
                if(substr(s,1,1)=="\"" && geo_ref(substr(s,2,length(s)-2))) geo++
                else {
                    if(keep!="") keep=keep ","
                    keep=keep s
                }
            }
            if(geo>before) return keep=="" ? "" : "[" keep "]"
        } else if(token[a]~/^"/) {
            s=token[a]
            count=split(substr(s,2,length(s)-2),items,",")
            for(i=1;i<=count;i++) {
                if(geo_ref(items[i])) geo++
                else {
                    if(last++) keep=keep ","
                    keep=keep items[i]
                }
            }
            if(geo>before) return last ? "\"" keep "\"" : ""
        }
        return part(a,b)
    }
    function geo_rule(a,b,    i,last,key,s,keep,before,sourceip,domains,active,seen,target) {
        if(token[a]!="{") return part(a,b)
        before=geo
        for(i=a+1;i<b;i=last+2) {
            last=value_end(i+2)
            key=key_at(i)
            seen[key]=i
            if(key=="\"sourceip\"") sourceip=(part(i+2,last)!="null")
            if(key=="\"domains\"") domains=(part(i+2,last)!="null")
        }
        for(i=a+1;i<b;i=last+2) {
            last=value_end(i+2)
            key=key_at(i)
            if(key ~ /^"(domains?|ip|sourceip|source|localip)"$/) {
                active=(i==seen[key] && !(key=="\"source\"" && sourceip || key=="\"domain\"" && domains))
                s=geo_match(i+2,last)
                if(s=="") {
                    if(active) {
                        target=token[geo_field(a,"\"outboundtag\"")]
                        if(target!~/^".+"$/ || target!=default_tag ||
                           token[geo_field(a,"\"balancertag\"")]~/^".+"$/) exit 42
                        return ""
                    }
                    continue
                }
                s=part(i,i+1) s
            } else s=part(i,last)
            if(keep!="") keep=keep ","
            keep=keep s
        }
        return geo==before ? part(a,b) : "{" keep "}"
    }
    function routing(a,b,    i,last,r,end,s,keep,rules,before,old) {
        before=geo
        for(i=a+1;i<b;i=last+2) {
            last=value_end(i+2)
            s=part(i,last)
            if(key_at(i)=="\"rules\"" && token[i+2]=="[") {
                rules=""; old=geo
                for(r=i+3;r<last;r=end+2) {
                    end=value_end(r)
                    s=geo_rule(r,end)
                    if(s!="") {
                        if(rules!="") rules=rules ","
                        rules=rules s
                    }
                }
                s=(geo==old ? part(i,last) : part(i,i+1) "[" rules "]")
            }
            if(keep!="") keep=keep ","
            keep=keep s
        }
        return geo==before ? part(a,b) : "{" keep "}"
    }
    function geo_fields(a,b,fields,scope,    i,last,key,s,keep,before,active,preferred,expected,drop) {
        if(token[a]!="{") return part(a,b)
        before=geo
        if(scope!="") {
            for(i=a+1;i<b;i=last+2) {
                last=value_end(i+2)
                key=key_at(i)
                if(key==scope) active=i
                if(scope=="\"domains\"" && key=="\"expectedips\"") preferred=i
            }
        }
        if(preferred) expected=geo_match(preferred+2,value_end(preferred+2))
        for(i=a+1;i<b;i=last+2) {
            last=value_end(i+2)
            key=key_at(i)
            if(key ~ fields) {
                s=(i==preferred ? expected : geo_match(i+2,last))
                if(key=="\"expectips\"" && preferred && expected=="") s="[]"
                if(s=="") {
                    if(i==active) drop=1
                    s="[]"
                }
                s=part(i,i+1) s
            } else s=part(i,last)
            if(keep!="") keep=keep ","
            keep=keep s
        }
        if(drop) return ""
        return geo==before ? part(a,b) : "{" keep "}"
    }
    function geo_list(a,b,kind,    i,last,s,keep,before) {
        if(token[a]!="[") return part(a,b)
        before=geo
        for(i=a+1;i<b;i=last+2) {
            last=value_end(i)
            s=geo_record(i,last,kind)
            if(s=="") continue
            if(keep!="") keep=keep ","
            keep=keep s
        }
        if(kind=="dns-server" && geo>before && keep=="") exit 42
        return geo==before && !(kind=="outbound" && userspace) ? part(a,b) : "[" keep "]"
    }
    function wg_settings(a,b,    i,last,s) {
        if(token[a]!="{") exit 1
        s="{\"noKernelTun\":true"
        for(i=a+1;i<b;i=last+2) {
            last=value_end(i+2)
            if(key_at(i)!="\"nokerneltun\"") s=s "," part(i,last)
        }
        userspace=1
        return s "}"
    }
    function geo_record(a,b,kind,    i,last,key,v,s,keep,before,type,child,nextkind) {
        if(token[a]!="{") return part(a,b)
        if(kind=="dns-server") return geo_fields(a,b,"^\"(domains|expectedips|expectips|unexpectedips)\"$","\"domains\"")
        if(kind=="dns-rule") return geo_fields(a,b,"^\"domain\"$","\"domain\"")
        if(kind=="freedom-rule") return geo_fields(a,b,"^\"ip\"$","\"ip\"")
        before=geo
        if(kind=="stream") {
            child=geo_field(a,"\"xhttpsettings\"")
            if(token[child]!="{") child=geo_field(a,"\"splithttpsettings\"")
            nextkind="xhttp"
        } else if(kind=="xhttp" || kind=="extra") {
            if(kind=="xhttp") child=geo_field(a,"\"extra\"")
            if(child) nextkind="extra"
            else { child=geo_field(a,"\"downloadsettings\""); nextkind="stream" }
        } else if(kind=="outbound" || kind=="mask") {
            for(i=a+1;i<b;i=value_end(i+2)+2) {
                key=key_at(i)
                if(token[i+2]~/^"/ && key==(kind=="outbound" ? "\"protocol\"" : "\"type\""))
                    type=tolower(token[i+2])
            }
        }
        for(i=a+1;i<b;i=last+2) {
            v=i+2
            last=value_end(v)
            key=key_at(i)
            s=part(v,last)
            if(v==child) s=geo_record(v,last,nextkind)
            else if(kind=="dns" && key=="\"servers\"") s=geo_list(v,last,"dns-server")
            else if(kind=="dns" && key=="\"hosts\"") s=geo_record(v,last,"dns-hosts")
            else if(kind=="dns-hosts" && geo_ref(substr(token[i],2,length(token[i])-2))) {
                geo++
                continue
            } else if(kind=="inbound" && key=="\"sniffing\"" && token[v]=="{") {
                s=geo_fields(v,last,"^\"(domainsexcluded|ipsexcluded)\"$","")
                sniffs[v]=s
            } else if(kind=="outbound" && key=="\"settings\"" && type=="\"dns\"") s=geo_record(v,last,"dns-out")
            else if(kind=="outbound" && key=="\"settings\"" && type=="\"wireguard\"") s=wg_settings(v,last)
            else if(kind=="outbound" && key=="\"settings\"" && (type=="\"freedom\"" || type=="\"direct\"")) s=geo_record(v,last,"freedom")
            else if(kind=="outbound" && key=="\"streamsettings\"") s=geo_record(v,last,"stream")
            else if(kind=="dns-out" && key=="\"rules\"") s=geo_list(v,last,"dns-rule")
            else if(kind=="freedom" && key=="\"finalrules\"") s=geo_list(v,last,"freedom-rule")
            else if(kind=="stream" && key=="\"finalmask\"") s=geo_record(v,last,"finalmask")
            else if(kind=="finalmask" && (key=="\"tcp\"" || key=="\"udp\"")) s=geo_list(v,last,"mask")
            else if(kind=="mask" && type=="\"filter\"" && key=="\"settings\"")
                s=geo_fields(v,last,"^\"(blockedsourceips|allowedsourceips)\"$","")
            if(keep!="") keep=keep ","
            keep=keep part(i,i+1) s
        }
        return geo==before && type!="\"wireguard\"" ? part(a,b) : "{" keep "}"
    }
    END {
        scan()
        if(token[1]!="{") exit 1
        clean_outbounds()
        first=geo_field(1,"\"outbounds\"")
        if(token[first]=="[") default_tag=token[geo_field(first+1,"\"tag\"")]
        for(k=2;k<n;k++) {
            if(level[k]!=1 || token[k+1]!=":") continue
            last=k+2
            while(last<n && !(level[last]==1 && (token[last]=="," || token[last]=="}"))) last++
            value=substr(text,start[k+2],finish[last-1]-start[k+2]+1)
            key=key_at(k)
            if(key=="\"log\"") {
                if(value=="null") {
                    for(name in fields) delete fields[name]
                    for(name in names) delete names[name]
                } else if(token[k+2]=="{") {
                    for(j=k+3;j<last;j++) {
                        if(level[j]!=2 || token[j+1]!=":") continue
                        end=j+2
                        while(end<last && !(level[end]==2 && (token[end]=="," || token[end]=="}"))) end++
                        key=key_at(j)
                        if(key ~ /^"(loglevel|dnslog|maskaddress)"$/) {
                            val=substr(text,start[j+2],finish[end-1]-start[j+2]+1)
                            if(val!="null" || !(key in fields)) {
                                fields[key]=val
                                names[key]=token[j]
                            }
                        }
                        j=end
                    }
                }
            } else if(key=="\"routing\"" && token[k+2]=="{") {
                if(geo_field(k+2,"\"script\"")) exit 1
                if(others!="") others=others ","
                others=others part(k,k+1) routing(k+2,last-1)
            } else if(key=="\"geodata\"") {
                geo++
            } else if(key ~ /^"(inbounds|outbounds|dns|policy|observatory|burstobservatory|fakedns|remarks)"$/) {
                if(key=="\"dns\"") value=geo_record(k+2,last-1,"dns")
                else if(key=="\"outbounds\"") value=geo_list(k+2,last-1,"outbound")
                else if(key=="\"inbounds\"") value=geo_list(k+2,last-1,"inbound")
                if(port=="" || key!="\"inbounds\"") {
                    if(others!="") others=others ","
                    others=others substr(text,start[k],start[k+2]-start[k]) value
                } else if(!listener && token[k+2]=="[") {
                    for(j=k+3;j<last;j++) {
                        if(level[j]!=3) continue
                        if(token[j]=="}") {
                            if(firsttag=="" && candidate!="\"\"") firsttag=candidate
                            if(proto=="\"socks\"" || proto=="\"mixed\"") {
                                if(!first_socks) { first_sniff=sniff; first_socks=1 }
                                if(candidate!="" && candidate!="\"\"") {
                                    tag=candidate; sniffing=sniff; listener=1; break
                                }
                            }
                            candidate=""; proto=""; sniff=""
                        } else if(token[j+1]==":") {
                            key=tolower(token[j])
                            if(key=="\"tag\"" && token[j+2]~/^"/) candidate=token[j+2]
                            if(key=="\"protocol\"") proto=tolower(token[j+2])
                            if(key=="\"sniffing\"") sniff=sniffs[j+2]
                        }
                    }
                }
            }
            k=last
        }
        key="\"loglevel\""
        severity=tolower(fields[key])
        if(severity!="\"error\"" && severity!="\"none\"") severity="\"warning\""
        if(test_level=="info") severity="\"info\""
        if(status!="") print (geo>0 ? 1 : 0)
        printf "{\"log\":{\"access\":\"none\",\"error\":\"%s\",\"loglevel\":%s",error,severity
        delete fields[key]
        while(1) {
            key=""
            for(name in fields) if(key=="" || name<key) key=name
            if(key=="") break
            printf ",%s:%s",names[key],fields[key]
            delete fields[key]
        }
        printf "}"
        if(port!="") {
            if(tag=="" || tag=="\"\"") tag=(firsttag!="" ? firsttag : "\"socks-in\"")
            printf ",\"inbounds\":[{\"tag\":%s,\"listen\":\"127.0.0.1\",\"port\":%s,\"protocol\":\"socks\",\"settings\":{\"udp\":true}",tag,port
            if(!listener) sniffing=first_sniff
            if(sniffing!="") printf ",\"sniffing\":%s",sniffing
            printf "}]"
        }
        if(others!="") printf ",%s",others
        print "}"
    }' -v error="$1" -v port="$2" -v status="${3:-}" -v test_level="${4:-}"
}

# In its awk program:
# - SOCKS sees loopback and its own port. These conditions can change
#   their verdict when a client connects to dokodemo directly.
# - Outbound selection is by prefix. Avoid adding a blackhole to a user pool.
# - Choose names outside the profile, including unused inboundTag rules.
xp_add_redirect() {   # TCP port, LAN address, guest address, LAN interface; sanitized production JSON on stdin
    xp_scan '
    function reserve(tag) {
        gsub(/^[[:space:]]+|[[:space:]]+$/, "", tag)
        reserved["\"" tag "\""]=1
    }
    function inbound_tags(a,b,    i,j,s,match_tag,nitems,items) {
        if(part(a,b)=="null") return "null"
        if(token[a]=="[") {
            for(i=a+1;i<b;i+=2) {
                if(token[i]!~/^"/ || index(token[i],"\\")) refused=1
                if(collect) reserve(substr(token[i],2,length(token[i])-2))
                if(token[i]==socks) match_tag=1
            }
            s=part(a,b-1)
        } else if(token[a]~/^"/ && !index(token[a],"\\")) {
            nitems=split(substr(token[a],2,length(token[a])-2),items,",")
            s="["
            for(j=1;j<=nitems;j++) {
                if(collect) reserve(items[j])
                if("\"" items[j] "\""==socks) match_tag=1
                if(j>1) s=s ","
                s=s "\"" items[j] "\""
            }
        } else { refused=1; return part(a,b) }
        if(collect || !match_tag) return part(a,b)
        if(lan!="") s=s "," ltag
        if(guest!="") s=s "," gtag
        return s "]"
    }
    function check_outbounds(a,b,    i,e,j,k,v) {
        if(token[a]!="[") return
        for(i=a+1;i<b;i=e+2) {
            e=value_end(i)
            if(token[i]!="{") continue
            for(j=i+1;j<e;j=k+2) {
                k=value_end(j+2)
                if(index(key_at(j),"\\")) refused=1
                if(key_at(j)!="\"sendthrough\"") continue
                v=tolower(part(j+2,k))
                if(v=="\"srcip\"" || v=="\"origin\"" || index(v,"\\")) refused=1
            }
        }
    }
    function rule(a,b,    i,j,k,s,v) {
        if(token[a]!="{") { refused=1; return "" }
        s="{"
        for(i=a+1;i<b;i=j+2) {
            j=value_end(i+2); k=key_at(i); v=part(i+2,j)
            if(k ~ /^"(source|sourceip|sourceport|localip|localport|process|localos|attrs)"$/ && v!="null") refused=1
            if(index(k,"\\")) refused=1
            if(k=="\"inboundtag\"") v=inbound_tags(i+2,j)
            if(i>a+1) s=s ","
            s=s part(i,i+1) v
        }
        return s "}"
    }
    function route(a,b,    i,j,r,e,k,s,v,hadrules) {
        if(token[a]!="{") {
            if(part(a,b)!="null") refused=1
            return collect ? part(a,b) : "{\"rules\":[" guard "]}"
        }
        s="{"
        for(i=a+1;i<b;i=j+2) {
            j=value_end(i+2); k=key_at(i); v=part(i+2,j)
            if(index(k,"\\") || k=="\"script\"" && v!="\"\"" && v!="null") refused=1
            if(k=="\"rules\"") {
                hadrules=1
                if(token[i+2]=="[") {
                    v="[" guard
                    for(r=i+3;r<j;r=e+2) {
                        e=value_end(r)
                        if(!collect || r>i+3) v=v ","
                        v=v rule(r,e)
                    }
                    v=v "]"
                } else if(!collect) {
                    if(v!="null") refused=1
                    v="[" guard "]"
                }
            }
            if(i>a+1) s=s ","
            s=s part(i,i+1) v
        }
        if(!collect && !hadrules) {
            if(s!="{") s=s ","
            s=s "\"rules\":[" guard "]"
        }
        return s "}"
    }
    function selector(a,b,    i,j,s,nitems,items) {
        if(part(a,b)=="null") return
        if(token[a]=="[") {
            for(i=a+1;i<b;i+=2) {
                s=token[i]
                if(s !~ /^"/ || index(s,"\\") || index(block_name,substr(s,2,length(s)-2))==1 || s=="\"\"") refused=1
            }
        } else if(token[a]~/^"/ && !index(token[a],"\\")) {
            s=substr(token[a],2,length(token[a])-2)
            nitems=split(s,items,",")
            if(s=="") refused=1
            for(j=1;j<=nitems;j++) if(items[j]=="" || index(block_name,items[j])==1) refused=1
        } else refused=1
    }
    function door(tag,addr,iface) {
        return ",{\"tag\":" tag ",\"listen\":\"" addr "\",\"port\":" rp ",\"protocol\":\"dokodemo-door\"," \
            "\"settings\":{\"network\":\"tcp\",\"followRedirect\":true},\"streamSettings\":{\"sockopt\":{\"tproxy\":\"redirect\"," \
            "\"customSockopt\":[{\"system\":\"linux\",\"level\":\"1\",\"opt\":\"25\",\"type\":\"str\",\"value\":\"" iface "\"}]}}" sniff "}"
    }
    END {
        scan()
        if(rp !~ /^109(0[1-9]|1[0-3])$/ || lan=="" && guest=="" || lan ~ /[^0-9.]/ || guest ~ /[^0-9.]/) exit 1
        if(lan!="" && (lanif=="" || lanif ~ /[^A-Za-z0-9_.-]/)) exit 1
        for(k=2;k<n;k=last+2) {
            last=value_end(k+2)
            if(key_at(k)=="\"inbounds\"") ib=k+2
        }
        if(token[ib]!="[" || token[ib+1]!="{" || closing[ib]!=closing[ib+1]+1) exit 1
        for(k=ib+2;k<closing[ib+1];k=last+2) {
            last=value_end(k+2)
            if(key_at(k)=="\"tag\"") socks=token[k+2]
            if(key_at(k)=="\"sniffing\"") sniff="," part(k,last)
        }
        if(socks !~ /^"/ || index(socks,"\\")) exit 1
        reserved[socks]=1
        block_name="enodia-redir-block"
        block="\"" block_name "\""
        for(k=2;k<n;k++) {
            if(token[k]==block) refused=1
            if(token[k+1]!=":") continue
            key=key_at(k)
            if(key ~ /^"(selector|subjectselector)"$/) selector(k+2,value_end(k+2))
            if(key ~ /^"(tag|outboundtag|fallbacktag)"$/ && index(token[k+2],"\\")) refused=1
        }
        collect=1
        for(k=2;k<n;k=last+2) {
            last=value_end(k+2); key=key_at(k)
            if(key=="\"routing\"") route(k+2,last)
            if(key=="\"outbounds\"") check_outbounds(k+2,last)
        }
        collect=0
        suffix=0
        do {
            tail=suffix++ "\""
            ltag="\"enodia-redir-lan-" tail; gtag="\"enodia-redir-guest-" tail
        } while(ltag in reserved || gtag in reserved)
        tags=""; addresses="\"127.0.0.0/8\",\"0.0.0.0/8\",\"169.254.0.0/16\""
        if(lan!="") { tags=ltag; addresses=addresses ",\"" lan "/32\"" }
        if(guest!="") { if(tags!="") tags=tags ","; tags=tags gtag; addresses=addresses ",\"" guest "/32\"" }
        guard_head="{\"type\":\"field\",\"inboundTag\":[" tags "],"
        guard=guard_head "\"port\":\"" rp "\",\"outboundTag\":" block "}," \
            guard_head "\"ip\":[" addresses "],\"outboundTag\":" block "}"
        out="{"
        for(k=2;k<n;k=last+2) {
            last=value_end(k+2); value=part(k+2,last); key=key_at(k)
            if(index(key,"\\")) refused=1
            if(key=="\"routing\"") { value=route(k+2,last); hasroute=1 }
            if(key=="\"outbounds\"") {
                if(token[k+2]!="[" || last<=k+3) exit 1
                value=part(k+2,last-1) ",{\"tag\":" block ",\"protocol\":\"blackhole\"}]"
                hasout=1
            }
            if(k+2==ib) {
                value=part(ib,last-1)
                if(lan!="") value=value door(ltag,lan,lanif)
                if(guest!="") value=value door(gtag,guest,"br-guest")
                value=value "]"
            }
            if(k>2) out=out ","
            out=out part(k,k+1) value
        }
        if(refused || !hasout) exit 1
        if(!hasroute) out=out ",\"routing\":{\"rules\":[" guard "]}"
        print out "}"
    }' -v rp="$1" -v lan="$2" -v guest="$3" -v lanif="$4"
}

xp_sanitize() {   # base arguments, then [redirect port, LAN address, guest address, LAN interface]; JSON on stdin
    if [ -z "${5:-}" ]; then xp_sanitize_base "$@"; return; fi
    [ -z "${3:-}" ] || return 1
    _xprs_base=$(xp_sanitize_base "$1" "$2" '' "${4:-}") || return 1
    printf '%s\n' "$_xprs_base" | xp_add_redirect "$5" "${6:-}" "${7:-}" "${8:-}"
}

xp_runtime() {   # <file> [SOCKS port] [error log] [geo status] [test level] [redirect port, addresses, LAN interface]
    _xpr_doc=$(xp_get "$1" '@') || return 1
    printf '%s\n' "$_xpr_doc" | xp_sanitize "${3:-/tmp/xray.log}" "${2:-}" "${4:-}" "${5:-}" "${6:-}" "${7:-}" "${8:-}" "${9:-}"
}

xp_reality_class() {
    case "$1" in
        ios|edge|qq|360|hellochrome_120|hellochrome_120_pq) printf 'incompatible' ;;
        random|randomized) printf 'intermittent' ;;
        *) return 1 ;;
    esac
}
XP_REALITY_TARGET=firefox
xp_reality_rev() {
    _xrr_sum=$(openssl dgst -sha256 < "$1" 2>/dev/null) || return 1
    printf '%s' "${_xrr_sum##* }"
}
xp_reality_failure() {   # <fp> <class> <revision> <this run's error log>
    [ -n "$2" ] && [ -n "$3" ] || return 0
    _xrr_ts='^[0-9/]+ [0-9:.]+'
    _xrr_cert="$_xrr_ts"' \[Error\] \[[0-9]+\] transport/internet/reality: REALITY: received real certificate \(potential MITM or redirection\)$'
    _xrr_retry="$_xrr_ts"' \[Info\] \[[0-9]+\] app/proxyman/outbound: .* > common/retry: \[transport/internet/reality: '
    _xrr_end='\] > common/retry: all retry attempts failed$'
    if ! grep -Eq -e "$_xrr_cert" -e "${_xrr_retry}REALITY: processed invalid connection$_xrr_end" "$4" 2>/dev/null; then
        [ "$1" = 360 ] && grep -Eq "${_xrr_retry}Current fingerprint 360Browser7\.5 does not support TLS 1\.3, REALITY handshake cannot establish\.$_xrr_end" "$4" 2>/dev/null || return 0
    fi
    printf ',"reality_fp":{"from":"%s","to":"%s","class":"%s","rev":"%s"}' "$1" "$XP_REALITY_TARGET" "$2" "$3"
}

# jsonfilter prints JSON null elements as no match. Split the validated JSON
# itself so such a row cannot hide later profiles or change their indices.
# Work on short chunks: on stock awk each substr() measures its input string,
# and jsonfilter emits the entire provider array on one line.
xp_profile_rows() (
    # Keep the writer's exit code independent of the splitter's stdout.
    exec 4>&1
    _xpr_status=$( {
        { xp_get "$1" '@' 3>&- 4>&-; printf 'p%s\n' "$?" >&3; } |
        LC_ALL=C awk '
    /^[[:space:]]*\[/ {
        array=1
        depth=quoted=escaped=0; row=""; bytes=length($0)
        for(offset=1;offset<=bytes;offset+=4096) {
            chunk=substr($0,offset,4096); size=length(chunk)
            start=(row!="" ? 1 : 0)
            for(i=1;i<=size;i++) {
                c=substr(chunk,i,1)
                if(quoted) {
                    if(escaped) escaped=0
                    else if(c=="\\") escaped=1
                    else if(c=="\"") quoted=0
                    continue
                }
                if(closed && c!~/[ \t\r\n]/) exit 1
                if(depth==1 && (c=="," || c=="]")) {
                    if(start) print row substr(chunk,start,i-start)
                    row=""; start=0
                    if(c=="]") closed=1
                } else if(depth==1 && !start && c!~/[ \t\r\n]/) start=i
                if(c=="\"") quoted=1
                if(c=="[" || c=="{") depth++
                if(c=="]" || c=="}") depth--
            }
            if(start) row=row substr(chunk,start)
        }
        next
    }
    {print}
    END { if(NR!=1 || (array && !closed)) exit 1 }' >&4 3>&- 4>&-
        printf 'a%s\n' "$?" >&3
    } 3>&1 )
    [ "$_xpr_status" = 'p0
a0' ]
)

# The flat form wins over stale server arrays. WireGuard's address array
# belongs to its local interface; xp_object exposes only address strings.
xp_servers() {   # <case-folded outbound JSON>
    _xsv_settings=$(xp_object "$(xp_read "$1" '@.settings')")
    [ -n "$_xsv_settings" ] || return 0
    case "$(xp_read "$_xsv_settings" '@.address')" in
        ''|null)
            xp_read "$_xsv_settings" '@.vnext[*]'
            xp_read "$_xsv_settings" '@.servers[*]'
            xp_read "$_xsv_settings" '@.peers[*]' ;;
        *) printf '%s\n' "$_xsv_settings" ;;
    esac
    return 0
}

xp_server_endpoint() {
    _xse_host=$(xp_read "$1" '@.address'); _xse_port=$(xp_read "$1" '@.port')
    if [ -z "$_xse_host" ] || [ "$_xse_host" = null ]; then
        _xse_peer=$(xp_read "$1" '@.endpoint')
        case "$_xse_peer" in *:*) _xse_host=${_xse_peer%:*}; _xse_port=${_xse_peer##*:} ;; esac
    fi
    case "$_xse_host" in \[*\]) _xse_host=${_xse_host#[}; _xse_host=${_xse_host%]} ;; esac
    # Match Go TrimSpace, keeping internal whitespace for the hostname filter.
    case "$_xse_host" in *[!A-Za-z0-9._:-]*) _xse_host=$(printf '%s\n' "$_xse_host" | LC_ALL=C awk '
        { if(NR>1) s=s "\n"; s=s $0 }
        END {
            ws="([[:space:]]|\302[\205\240]|\341\232\200|\342\200[\200-\212\250\251\257]|\342\201\237|\343\200\200)+"
            sub("^" ws,"",s); sub(ws "$","",s); print s
        }') ;; esac
    case "$_xse_host" in ''|null|*[!A-Za-z0-9._:-]*) return 1 ;; esac
    case "$_xse_port" in *[!0-9]*) _xse_port='' ;; esac
    printf '%s\t%s\n' "$_xse_host" "$_xse_port"
}

# Only dial-capable protocol schemas have server settings. Helper and
# unknown outbounds are copied as-is and Xray alone validates the graph.
xp_dialer_types() { grep -Ei '^(vless|vmess|trojan|shadowsocks|http|socks|wireguard|hysteria|masque)$'; }

xp_outbound_endpoints() {
    _xoe_outbound=$(xp_object "$1")
    xp_read "$_xoe_outbound" '@.protocol' | xp_dialer_types >/dev/null || return 1
    _xoe_rows=$(xp_servers "$_xoe_outbound" | while IFS= read -r _xoe_server; do
        xp_server_endpoint "$(xp_object "$_xoe_server")"
    done)
    [ -n "$_xoe_rows" ] || return 1
    printf '%s\n' "$_xoe_rows"
    _xoe_stream=$(xp_object "$(xp_read "$_xoe_outbound" '@.streamsettings')")
    [ -n "$_xoe_stream" ] || return 0
    xp_server_endpoint "$_xoe_stream" || :
    _xoe_http=$(xp_read "$_xoe_stream" '@.xhttpsettings')
    [ -n "$_xoe_http" ] || _xoe_http=$(xp_read "$_xoe_stream" '@.splithttpsettings')
    [ -n "$_xoe_http" ] || return 0
    _xoe_http=$(xp_object "$_xoe_http")
    _xoe_extra=$(xp_object "$(xp_read "$_xoe_http" '@.extra')")
    _xoe_download=$(xp_read "$_xoe_extra" '@.downloadsettings')
    [ -n "$_xoe_download" ] || _xoe_download=$(xp_read "$_xoe_http" '@.downloadsettings')
    xp_server_endpoint "$(xp_object "$_xoe_download")" || :
}

xp_endpoints() {
    xp_read "${2-$(xp_object "$(xp_get "$1" '@')")}" '@.outbounds[*]' | while IFS= read -r _xep_outbound; do
        xp_outbound_endpoints "$_xep_outbound" || :
    done | sort -u
}

# Every member of a provider profile, independent of outbound and account
# order. Transport tuning and the provider's display name can change in place.
xp_subscription_rows() {
    xp_read "${2-$(xp_object "$(xp_get "$1" '@')")}" '@.outbounds[*]' | while IFS= read -r _xsi_ob; do
        _xsi_doc=$(xp_object "$_xsi_ob")
        _xsi_proto=$(xp_read "$_xsi_doc" '@.protocol' | xp_dialer_types) || continue
        xp_servers "$_xsi_doc" | while IFS= read -r _xsi_item; do
            _xsi_server=$(xp_object "$_xsi_item")
            _xsi_ep=$(xp_server_endpoint "$_xsi_server") || continue
            _xsi_ids=$(
                case "$_xsi_proto" in
                    vless|vmess)
                        _xsi_users=$(xp_read "$_xsi_server" '@.users[*].id')
                        [ -n "$_xsi_users" ] || _xsi_users=$(xp_read "$_xsi_server" '@.users[*].uuid')
                        [ -n "$_xsi_users" ] || _xsi_users=$(xp_read "$_xsi_server" '@.id')
                        printf '%s\n' "${_xsi_users:-$(xp_read "$_xsi_server" '@.uuid')}" ;;
                    trojan|shadowsocks) xp_read "$_xsi_server" '@.password' ;;
                    socks|http)
                        # The legacy servers[].users[] and flat Xray forms hold the same account.
                        _xsi_proxy=$(xp_read "$_xsi_server" '@.users[0]')
                        for _xsi_key in user pass; do
                            _xsi_value=$(xp_read "${_xsi_proxy:-$_xsi_server}" "@.$_xsi_key")
                            [ -z "$_xsi_value" ] || printf '%s=%s\n' "$_xsi_key" "$_xsi_value"
                        done ;;
                    wireguard) xp_read "$_xsi_server" '@.publickey' ;;
                    *)
                        for _xsi_key in id uuid auth password username; do
                            xp_read "$_xsi_server" "@.$_xsi_key"
                        done ;;
                esac | LC_ALL=C sort -u | lbl_sha256
            ) || exit 2
            printf '%s\t%s\t%s\n' "$_xsi_proto" "$(printf '%s' "$_xsi_ep" | tr 'A-Z' 'a-z')" "$_xsi_ids"
        done || exit 2
    done
}
xp_subscription_ids() {
    # A subset of the members can identify a different saved profile.
    _xsi_rows=$(xp_subscription_rows "$@") || return 2
    [ -n "$_xsi_rows" ] || return 0
    printf '%s\n' "$_xsi_rows" | LC_ALL=C sort -u || return 2
}
# Count raw outbounds separately from the endpoint set: distinct paths may
# dial the same host. Auxiliary outbounds without servers do not count.
xp_pool() {
    _xpl_doc=${2-$(xp_object "$(xp_get "$1" '@')")}
    _xpl_routing=$(xp_object "$(xp_read "$_xpl_doc" '@.routing')")
    [ -z "$(xp_read "$_xpl_routing" '@.balancers[0]')" ] || return 0
    [ "$(xp_read "$_xpl_doc" '@.outbounds[*]' | while IFS= read -r _xpl_ob; do
        xp_read "$(xp_object "$_xpl_ob")" '@.protocol'
    done | xp_dialer_types | wc -l)" -gt 1 ]
}

# Scalar metadata is for list/ping/link callers, never admission.
xp_quote() {
    printf '%s' "$1" | awk '
        BEGIN { printf "\""; for(i=1;i<32;i++) controls[sprintf("%c",i)]=sprintf("\\u%04x",i) }
        { if(NR>1) printf "\\n"; for(i=1;i<=length($0);i++) {
            c=substr($0,i,1)
            if(c=="\\") printf "\\\\"
            else if(c=="\"") printf "\\\""
            else if(c in controls) printf "%s",controls[c]
            else printf "%s",c
        } }
        END { printf "\"" }'
}
xp_canonical_ob() {   # <outbound JSON> [form]
    # A standalone link has no other outbounds to dial through, including a separate XHTTP download path.
    if [ "${3:-}" = standalone ]; then
        printf '%s\n' "$1" | xp_scan '
        END {
            scan()
            for(i=2;i<n;i++) {
                if(token[i+1]!=":") continue
                if(key_at(i)=="\"dialerproxy\"" && token[i+2]~/^"./ && token[i+2]!="\"\"") exit 1
                if(key_at(i)=="\"proxysettings\"" && token[i+2]=="{")
                    for(j=i+3;j<closing[i+2];j=value_end(j+2)+2)
                        if(key_at(j)=="\"tag\"" && token[j+2]~/^"./ && token[j+2]!="\"\"") exit 1
            }
        }' || return 1
    fi
    _xco_outbound=$(xp_object "$1")
    _xco_proto=$(xp_read "$_xco_outbound" '@.protocol' | tr 'A-Z' 'a-z')
    printf '%s\n' "$_xco_proto" | xp_dialer_types >/dev/null || return 1
    _xco_servers=$(xp_servers "$_xco_outbound")
    _xco_server=$(xp_object "$(printf '%s\n' "$_xco_servers" | head -n1)")
    _xco_endpoint=$(xp_server_endpoint "$_xco_server") || return 1
    _xco_tab=$(printf '\t')
    _xco_account=$(xp_object "$(xp_read "$_xco_server" '@.users[0]')")
    _xco_form_fields=''
    if [ "${2:-}" = form ]; then
        _xco_form_fields='method encryption alterid security'
        [ "$(printf '%s\n' "$_xco_servers" | wc -l)" -eq 1 ] || return 1
        _xco_port=${_xco_endpoint#*"$_xco_tab"}
        [ "${_xco_port:-0}" -ge 1 ] && [ "$_xco_port" -le 65535 ] || return 1
        case "$_xco_proto" in
            vless|vmess)
                [ -z "$(xp_read "$_xco_server" '@.users[1]')" ] || return 1
                [ -n "$(xp_read "${_xco_account:-$_xco_server}" '@.id')" ] || return 1 ;;
            trojan|shadowsocks)
                [ -n "$(xp_read "$_xco_server" '@.password')" ] || return 1
                [ "$_xco_proto" != shadowsocks ] || [ -n "$(xp_read "$_xco_server" '@.method')" ] || return 1 ;;
            *) return 1 ;;
        esac
    fi
    [ -n "$_xco_account" ] || _xco_account=$_xco_server
    printf '{"protocol":'; xp_quote "$_xco_proto"
    printf ',"tag":'; xp_quote "$(xp_read "$_xco_outbound" '@.tag')"
    printf ',"address":'; xp_quote "${_xco_endpoint%%"$_xco_tab"*}"
    printf ',"port":'; xp_quote "${_xco_endpoint#*"$_xco_tab"}"
    printf ',"account":{'
    _xco_sep=''
    for _xco_key in id password flow ${_xco_form_fields:-}; do
        printf '%s"%s":' "$_xco_sep" "$_xco_key"
        xp_quote "$(xp_read "$_xco_account" "@.$_xco_key")"
        _xco_sep=,
    done
    _xco_stream=$(xp_read "$_xco_outbound" '@.streamsettings')
    [ -n "$_xco_stream" ] || _xco_stream='{}'
    printf '},"streamSettings":%s}\n' "$_xco_stream"
}
xp_first() {
    _xpf_doc=${3-$(xp_object "$(xp_get "$1" '@')")}
    _xpf_i=0
    while _xpf_ob=$(xp_read "$_xpf_doc" "@.outbounds[$_xpf_i]") && [ -n "$_xpf_ob" ]; do
        if [ "${2:-}" = form ]; then
            if _xpf_member=$(xp_canonical_ob "$_xpf_ob" form); then
                printf '{"index":%s,%s\n' "$_xpf_i" "${_xpf_member#\{}"
                return 0
            fi
        elif xp_canonical_ob "$_xpf_ob"; then
            return 0
        fi
        _xpf_i=$((_xpf_i+1))
    done
    return 1
}
# Private editor/export metadata is served alongside the original file.
xp_view() {
    _xpv_file=$1
    _xpv_pool=false
    xp_pool "$_xpv_file" && _xpv_pool=true
    _xpv_member=''
    if [ "$_xpv_pool" = false ]; then _xpv_member=$(xp_first "$_xpv_file" form); fi
    _xpv_valid=false
    if [ -n "$_xpv_member" ] || [ -n "$(xp_endpoints "$_xpv_file")" ]; then _xpv_valid=true; fi
    printf '{"pool":%s,"valid":%s,"member":%s,"remark":' "$_xpv_pool" "$_xpv_valid" "${_xpv_member:-null}"
    xp_quote "$(xp_get "$_xpv_file" '@.remarks')"
    if [ "$_xpv_pool" = true ] && [ "${2:-}" = export ]; then
        # Keep editor metadata scalar. The export card can request each representable
        # outbound of the same open file, retaining original indices across skipped rows.
        printf ',"members":['
        xp_read "$(xp_object "$(xp_get "$_xpv_file" '@')")" '@.outbounds[*]' | (
            _xpv_i=0; _xpv_sep=''
            while IFS= read -r _xpv_ob; do
                if _xpv_m=$(xp_canonical_ob "$_xpv_ob" form standalone); then
                    printf '%s{"index":%s,%s' "$_xpv_sep" "$_xpv_i" "${_xpv_m#\{}"
                    _xpv_sep=,
                fi
                _xpv_i=$((_xpv_i+1))
            done
        )
        printf ']'
    fi
    printf '}\n'
}
xp_field() { xp_first "$1" '' ${3:+"$3"} | jsonfilter -e "@.$2" 2>/dev/null; }
xp_reality_fp() {   # unambiguous REALITY stream, from the existing outbound reader
    _xrf_doc=$(xp_get "$1" '@') || return 1
    [ "$(printf '%s\n' "$_xrf_doc" | grep -oi '"realitysettings"[[:space:]]*:' | wc -l)" -eq 1 ] || return 1
    _xrf_doc=$(xp_object "$_xrf_doc")
    xp_pool "$1" "$_xrf_doc" && return 1
    _xrf_stream=$(xp_object "$(xp_read "$(xp_first "$1" '' "$_xrf_doc")" '@.streamSettings')")
    [ "$(xp_read "$_xrf_stream" '@.security' | tr 'A-Z' 'a-z')" = reality ] || return 1
    xp_read "$(xp_object "$(xp_read "$_xrf_stream" '@.realitysettings')")" '@.fingerprint'
}

# THE SERVER LIST'S ROWS (cgi-bin/list), CACHED BY CONTENT. Reading one profile costs ~0.3 s on the router (the JSON scanner runs
# several times per file): 91 profiles held `/cgi-bin/list` 22 s on AX3600 and 12 s on BE7000 (walk 19.11.2026) — every «Серверы»
# screen and every link to a server waited that long. A file's rows depend only on its bytes and on this library, so they are kept
# in RAM under the file's md5 and the library's md5: a file seen before costs no process, a new or edited one pays once. Display
# metadata only. CGI reads a snapshot without decoding. Imports and the background reader share one atomic publisher.
XP_META_CACHE=${XP_META_CACHE:-/tmp/enodia-xray-meta}
XP_META_PUBLISH_LOCK=${XP_META_PUBLISH_LOCK:-$XP_META_CACHE.lock}
XP_LIB=${XP_LIB:-${ENODIA_DIR:+$ENODIA_DIR/xray-profile-lib.sh}}
# The version key is the code THIS process runs, hashed when it was sourced: an update replacing the file under a running list or
# warm-up made the old parser's rows carry the new key (review 3), and the new code then trusted them.
XP_LIB_MD5=
if [ -n "$XP_LIB" ] && [ -f "$XP_LIB" ]; then XP_LIB_MD5=$(md5sum < "$XP_LIB" 2>/dev/null | cut -c1-32); fi
if ! command -v lbl_live_sums >/dev/null 2>&1 && [ -f "$ENODIA_DIR/label-lib.sh" ]; then
    . "$ENODIA_DIR/label-lib.sh"
fi
_xmr_snapshot() {   # A read racing with publication still sees one complete version.
    _xms_old=$(cat "$XP_META_CACHE" 2>/dev/null)
    case "$_xms_old" in "v	${XP_LIB_MD5:-none}"|"v	${XP_LIB_MD5:-none}
"*) printf '%s\n' "$_xms_old" ;; *) printf 'v\t%s\n' "${XP_LIB_MD5:-none}" ;; esac
}
_xmr_output() {   # cache, hashes, [cached-only]
    printf '%s\n--\n%s\n' "$1" "$2" | awk -v cached="${3:-}" '
        $0 == "--" { part++; next }
        $0 == "" { next }
        part == 0 { if (substr($0, 1, 2) == "v\t") next; h = substr($0, 1, 32); row[h, ++c[h]] = substr($0, 34); next }
        { h = substr($0, 1, 32); p = substr($0, 34)
          if (cached) {
              if (!(h in c)) { missing++; next }
              print "F\t" p
          }
          for (i = 1; i <= c[h]; i++) { x = row[h, i]; if (x == ".") continue
              t = index(x, "\t"); if (t) print substr(x, 1, t - 1) "\t" p substr(x, t); else print x "\t" p } }
        END { if (cached) print "M\t" missing+0 }'
}
_xmr_merge() {   # old rows, staged rows, live hashes
    printf '%s\n--\n%s\n--\n%s\n' "$1" "$2" "$3" | awk -v ver="${XP_LIB_MD5:-none}" '
        $0 == "--" { part++; next }
        $0 == "" { next }
        { h = substr($0, 1, 32) }
        part == 0 { if (substr($0, 1, 2) != "v\t") r[++n] = $0; next }
        part == 1 { if (substr($0, 1, 2) != "!\t") { new[h] = 1; a[++m] = $0 }; next }
        { live[h] = 1; count++ }
        END {
            if (!count) exit
            print "v\t" ver
            for (i = 1; i <= n; i++) { h = substr(r[i], 1, 32); if (h in live && !(h in new)) print r[i] }
            for (i = 1; i <= m; i++) if (substr(a[i], 1, 32) in live && !written[a[i]]++) print a[i]
        }'
}
xp_meta_publish() (   # rows prepared by the background reader or a private import
    command -v lbl_lock_take >/dev/null 2>&1 && command -v pid_runs >/dev/null 2>&1 || return 0
    lbl_lock_take "$XP_META_PUBLISH_LOCK" 'xray-transport\.sh meta-warm|subs-import\.sh' || return 0
    trap 'lbl_lock_drop "$XP_META_PUBLISH_LOCK"' EXIT
    trap 'exit 1' HUP INT TERM PIPE
    # A pre-update worker cannot replace a cache written by the new parser.
    if [ -n "$XP_LIB_MD5" ] && [ "$(md5sum < "$XP_LIB" 2>/dev/null | cut -c1-32)" != "$XP_LIB_MD5" ]; then return 0; fi
    _xmp_rows=$1
    # Re-read the cache and the current directory under the short publication lock. A boot fill can finish after an import.
    set --
    for _xmp_file in "$ENODIA_STATE"/xray-configs/*.json; do [ ! -f "$_xmp_file" ] || set -- "$@" "$_xmp_file"; done
    _xmp_live=
    if [ "$#" -gt 0 ]; then _xmp_live=$(lbl_sum_pair "$@") || return 0; fi
    _xmp_old=$(_xmr_snapshot)
    _xmp_new=$(_xmr_merge "$_xmp_old" "$_xmp_rows" "$_xmp_live")
    if [ "$_xmp_new" != "$_xmp_old" ]; then lbl_commit "$XP_META_CACHE" "$_xmp_new" || :; fi
)
xp_meta_stage() {   # private, unchanged file; stdout goes into the import's temporary rows
    _xms_hash=$(md5sum < "$1" 2>/dev/null | cut -c1-32)
    [ "${#_xms_hash}" -eq 32 ] || return 0
    _xms_src=$1; shift
    if [ "${1:-}" = --prepared ]; then
        _xms_rows=$(xp_meta_file "$_xms_src" "$2" "$3") || return 0
    elif [ "$#" -gt 0 ]; then
        xp_get "$_xms_src" '@' >/dev/null || return 0
        _xms_rows=$(xp_meta_values "$@")
    else
        _xms_rows=$(xp_meta_file "$_xms_src") || return 0
    fi
    if [ -n "$_xms_rows" ]; then
        _xms_prefixed=$(printf '%s\n' "$_xms_rows" | sed "s/^/$_xms_hash	/") || return 1
        printf '%s\n' "$_xms_prefixed"
    else
        printf '%s\t.\n' "$_xms_hash"
    fi
}
xp_meta_kick() {
    [ -f "$ENODIA_DIR/xray-transport.sh" ] && [ -x /bin/nice ] || return 0
    # The importer is already preparing rows for the new files, so do not scan them again in the background.
    if [ -f "$ENODIA_DIR/subs-import.sh" ] && sh "$ENODIA_DIR/subs-import.sh" running >/dev/null 2>&1; then return 0; fi
    command -v daemon_exec_nofile >/dev/null 2>&1 || { [ -f "$ENODIA_DIR/daemon-lib.sh" ] && . "$ENODIA_DIR/daemon-lib.sh"; } || return 1
    _xmk_pidfile="$XP_META_CACHE-warm.pid"
    _xmk_pid=$(cat "$_xmk_pidfile" 2>/dev/null | tr -cd '0-9')
    if [ -n "$_xmk_pid" ] && { tr '\000' ' ' < "/proc/$_xmk_pid/cmdline"; } 2>/dev/null | grep -q 'xray-transport\.sh meta-warm'; then return 0; fi
    daemon_exec_nofile start-stop-daemon -S -b -m -p "$_xmk_pidfile" \
        -x /bin/nice -- -n 19 /bin/sh "$ENODIA_DIR/xray-transport.sh" meta-warm </dev/null >/dev/null 2>&1 3>&- || :
}
xp_meta_file() {   # <file> — `P` (a pool), `R⇥host` (a chain's relay, the address the router dials), `K⇥key⇥value`; 2 — unread
    # The reader itself failed (no jsonfilter, a fork refused under the boot's memory pressure, not JSON): rows read now would be
    # blank, and cached they would stay blank after recovery (review 2) — code 2, the caller answers without caching.
    if [ "$#" -gt 1 ]; then _xmf_doc=$2
    else
        _xmf_doc=$(xp_get "$1" '@') || return 2
        _xmf_doc=$(xp_object "$_xmf_doc")
        if xp_file_unsupported_transport "$1"; then printf 'U\n'; fi
    fi
    if xp_pool "$1" "$_xmf_doc"; then printf 'P\n'; fi
    if grep -q '"dialerProxy"' "$1" 2>/dev/null; then
        _xmf_rh=$(printf '%s\n' "${3-$(xp_endpoints "$1" "$_xmf_doc")}" | head -n 1 | cut -f1 | tr -cd 'A-Za-z0-9.:-')
        [ -z "$_xmf_rh" ] || printf 'R\t%s\n' "$_xmf_rh"
    fi
    _xmf_m=$(xp_first "$1" '' "$_xmf_doc")
    [ -n "$_xmf_m" ] || return 0
    xp_meta_values "$(xp_read "$_xmf_m" '@.protocol')" "$(xp_read "$_xmf_m" '@.address')" \
        "$(xp_read "$_xmf_m" '@.account.flow')" "$(xp_read "$_xmf_m" '@.streamSettings.network')" \
        "$(xp_read "$_xmf_m" '@.streamSettings.security')" "$(_xmf_tls_value serverName)" "$(_xmf_tls_value fingerprint)"
}
_xmf_tls_value() {
    _xmt_value=$(xp_read "$_xmf_m" "@.streamSettings.realitySettings.$1")
    if [ -n "$_xmt_value" ]; then printf '%s' "$_xmt_value"; else xp_read "$_xmf_m" "@.streamSettings.tlsSettings.$1"; fi
}
# Rows of xp_meta_file for each file as `TYPE⇥path[⇥…]`, in the order of the files. Cache: line 1 `v⇥<library md5>`, then
# `<file md5>⇥<row>` (`.` — a file without rows). A path is taken from the arguments, never parsed, so a space, a colon or a
# backslash in a drive's mount point survives.
xp_meta_rows() {   # <file>… (none — the cache goes too: it holds what the directory holds)
    _xmr_mode=
    case "${1:-}" in --cached|--warm) _xmr_mode=$1; shift ;; esac
    if [ "$_xmr_mode" = --cached ]; then
        [ $# -gt 0 ] || { printf 'M\t0\n'; return 0; }
        if _xmr_sums=$(lbl_live_sums "$@"); then
            _xmr_cached=$(_xmr_output "$(_xmr_snapshot)" "$_xmr_sums" 1)
            printf '%s\n' "$_xmr_cached"
            case "$_xmr_cached" in *"M	0") ;; *) xp_meta_kick ;; esac
        else
            printf 'M\t%s\n' "$#"
            xp_meta_kick
        fi
        return 0
    fi
    if [ "$_xmr_mode" = --warm ] && [ $# -eq 0 ]; then xp_meta_publish ""; return 0; fi
    [ $# -gt 0 ] || { rm -f "$XP_META_CACHE"; return 0; }
    # A file that vanished since the glob (a subscription pruning its servers) shifts the count: the rest is hashed again without it,
    # rather than every profile read anew (review 3: one pruned file put a hot list of 90 back on the full read).
    if ! _xmr_sums=$(lbl_sum_pair "$@"); then
        _xmr_n=$#
        while [ "$_xmr_n" -gt 0 ]; do _xmr_p=$1; shift; [ ! -f "$_xmr_p" ] || set -- "$@" "$_xmr_p"; _xmr_n=$((_xmr_n-1)); done
        [ $# -gt 0 ] || return 0
        _xmr_sums=$(lbl_sum_pair "$@") || _xmr_sums=
    fi
    if [ -z "$_xmr_sums" ]; then
        for _xmr_p in "$@"; do
            xp_meta_file "$_xmr_p" | while IFS= read -r _xmr_r; do
                case "$_xmr_r" in *"	"*) printf '%s\t%s\t%s\n' "${_xmr_r%%	*}" "$_xmr_p" "${_xmr_r#*	}" ;; *) printf '%s\t%s\n' "$_xmr_r" "$_xmr_p" ;; esac
            done
        done
        return 0
    fi
    _xmr_old=$(_xmr_snapshot)
    _xmr_add=$(printf '%s\n--\n%s\n' "$_xmr_old" "$_xmr_sums" | awk '
        $0 == "--" { part++; next }
        part == 0 { have[substr($0, 1, 32)] = 1; next }
        $0 != "" { h = substr($0, 1, 32); if (!(h in have) && !(h in seen)) { seen[h] = 1; print h "\t" substr($0, 34) } }' |
        while IFS='	' read -r _xmr_h _xmr_p; do
            _xmr_rows=$(xp_meta_file "$_xmr_p"); _xmr_rc=$?
            # A FILE THAT CHANGED SINCE IT WAS HASHED (the editor saved it, a subscription replaced or removed it) has rows of
            # other bytes: cached under the old hash they would also become the rows of an unchanged byte-identical twin (review
            # 1). They answer this request only (`!`, never cached); the next request reads the file anew. So do rows of a read
            # that failed (code 2, review 2).
            if [ "$_xmr_rc" != 0 ] || [ "$(md5sum < "$_xmr_p" 2>/dev/null | cut -c1-32)" != "$_xmr_h" ]; then
                printf '%s\n' "$_xmr_rows" | while IFS= read -r _xmr_r; do
                    [ -n "$_xmr_r" ] || continue
                    case "$_xmr_r" in *"	"*) printf '!\t%s\t%s\t%s\n' "${_xmr_r%%	*}" "$_xmr_p" "${_xmr_r#*	}" ;; *) printf '!\t%s\t%s\n' "$_xmr_r" "$_xmr_p" ;; esac
                done
            elif [ -n "$_xmr_rows" ]; then printf '%s\n' "$_xmr_rows" | sed "s/^/$_xmr_h	/"; else printf '%s\t.\n' "$_xmr_h"; fi
        done)
    if [ "$_xmr_mode" = --warm ]; then xp_meta_publish "$_xmr_add"; return 0; fi
    _xmr_new=$(_xmr_merge "$_xmr_old" "$_xmr_add" "$_xmr_sums")
    if [ "$_xmr_new" != "$_xmr_old" ] && command -v lbl_commit >/dev/null 2>&1; then lbl_commit "$XP_META_CACHE" "$_xmr_new" || :; fi
    _xmr_output "$_xmr_new" "$_xmr_sums"
    printf '%s\n' "$_xmr_add" | sed -n 's/^!	//p'
}

# Check the exact sanitized file with the installed engine. Its failure
# output can echo provider secrets, so report a fixed reason to the caller.
# Serialized through the shared xray-test admission lock and daemon_ram_room so
# low-RAM routers (e.g. AX3600 with live xray at ~75 MB available) never spawn
# a second UPX-packed xray into SIGSEGV/OOM; confirmed engine crashes also fall
# back to structural validation while normal rejections stay fail-closed.
xp_geo_notice() { printf '%s\n' 'правила провайдера по geosite/geoip не применяются — разделение делает роутер'; }
xp_test_skip_notice() {
    case "${1:-${XP_SKIP_REASON:-ram}}" in
        oom)   printf '%s\n' 'проверка Xray (run -test) прервана из-за нехватки памяти (OOM) — конфиг проверен структурно' ;;
        busy)  printf '%s\n' 'проверка Xray (run -test) пропущена — движок занят другой задачей; конфиг проверен структурно' ;;
        crash) printf '%s\n' 'проверка Xray (run -test) завершилась аварийно — конфиг проверен структурно' ;;
        nobin) printf '%s\n' 'проверка Xray (run -test) пропущена — бинарь Xray не найден; конфиг проверен структурно' ;;
        *)     printf '%s\n' 'проверка Xray (run -test) пропущена из-за нехватки памяти — конфиг проверен структурно' ;;
    esac
}
xp_asset_dir() { dirname "$1"; }
XP_ADMIT_DIR=${XP_ADMIT_DIR:-/tmp/enodia-xray-test.admit}
XP_ADMIT_HOLDERS=${XP_ADMIT_HOLDERS:-'xray-test|packages\.sh|subs-import|subs-update|cgi-bin/action'}
XP_ADMIT_WAIT=${XP_ADMIT_WAIT:-15}
XP_TEST_TIMEOUT=${XP_TEST_TIMEOUT:-15}
XP_DRAIN_SECS=${XP_DRAIN_SECS:-5}
XP_VERIFIED_DIR=${XP_VERIFIED_DIR:-/tmp/enodia-xray-verified.d}
XP_VERIFIED_CACHE=${XP_VERIFIED_CACHE:-$XP_VERIFIED_DIR/cache}
_XP_ADMIT_MINE=0
_XP_ADMIT_SEQ=0
_XP_ADMIT_TOK=''
_XP_GML=''
_XP_RELAXED=0
_XP_STAMP_KEY=''
_XP_STAMP_VAL=''
_xp_load_daemon_lib() {
    if ! command -v daemon_admit_try >/dev/null 2>&1 && [ -f "${ENODIA_DIR:-/data/usr/app/enodia}/daemon-lib.sh" ]; then
        . "${ENODIA_DIR:-/data/usr/app/enodia}/daemon-lib.sh"
    fi
}
xp_ram_room() {   # -> 0 room for a second xray, 1 low RAM
    _xp_load_daemon_lib
    # The shared Go pool (daemon-lib.sh::go_admit, MOD-1b): the import check is a test — the lowest rank, and the RSS loan. Its lease
    # names the cap the check's engine runs under (_XP_GML) and goes with xp_admit_drop.
    _XP_GML=''; _XP_RELAXED=0
    if command -v go_admit >/dev/null 2>&1; then
        go_admit xray test
        case "$?" in
            0) _XP_RELAXED=${GO_RELAXED:-0}; _XP_GML=$(sh "${ENODIA_DIR:-/data/usr/app/enodia}/net-tune.sh" memlimit-env xray test 2>/dev/null | grep -E '^GOMEMLIMIT=[0-9]+MiB$'); return 0 ;;
            1) return 1 ;;
        esac
    fi
    if command -v daemon_ram_room >/dev/null 2>&1; then
        daemon_ram_room "${DAEMON_GO_NEED_KB:-40960}"
        return $?
    fi
    _xrr_kb=$(LC_ALL=C awk '
        /^MemAvailable:/ && $2 ~ /^[0-9]+$/ { a = $2; ha = 1; exit }
        /^MemFree:/ && $2 ~ /^[0-9]+$/ { f = $2; hf = 1 }
        END { if (ha) print a; else if (hf) print f; else exit 1 }
    ' "${MEMINFO:-/proc/meminfo}" 2>/dev/null) || return 0
    case "$_xrr_kb" in ''|*[!0-9]*) return 0 ;; esac
    [ "$_xrr_kb" -ge $(( ${DAEMON_GO_NEED_KB:-40960} + ${DAEMON_RAM_RESERVE_KB:-49152} )) ]
}
xp_admit_drop() {
    if command -v go_release >/dev/null 2>&1; then go_release; fi
    _XP_GML=''; _XP_RELAXED=0
    [ "${_XP_ADMIT_MINE:-0}" = 1 ] || return 0
    _XP_ADMIT_MINE=0
    _xp_load_daemon_lib
    if command -v daemon_admit_drop >/dev/null 2>&1; then
        daemon_admit_drop "$XP_ADMIT_DIR" "$_XP_ADMIT_TOK"
    elif [ -d "$XP_ADMIT_DIR" ] && [ "$(cat "$XP_ADMIT_DIR/tok" 2>/dev/null)" = "$_XP_ADMIT_TOK" ]; then
        _XP_ADMIT_SEQ=$((${_XP_ADMIT_SEQ:-0}+1))
        _xad_rel="$XP_ADMIT_DIR.rel.$$.$_XP_ADMIT_SEQ"
        mv "$XP_ADMIT_DIR" "$_xad_rel" 2>/dev/null && rm -rf "$_xad_rel" 2>/dev/null
    fi
    _XP_ADMIT_TOK=''
    return 0
}
xp_admit_take() {   # -> 0 acquired, 2 admission busy/unavailable; sets _XP_ADMIT_SLEPT
    _xp_load_daemon_lib
    _xat_i=0
    _XP_ADMIT_SLEPT=0
    _xat_max=$XP_ADMIT_WAIT
    case "$_xat_max" in ''|*[!0-9]*) _xat_max=15 ;; esac
    _XP_ADMIT_SEQ=$((${_XP_ADMIT_SEQ:-0}+1))
    _xat_tok="$$:$_XP_ADMIT_SEQ"
    while :; do
        _xat_ns=''; [ "$_xat_max" -gt 0 ] || _xat_ns=nosleep
        if command -v daemon_admit_try >/dev/null 2>&1; then
            if daemon_admit_try "$XP_ADMIT_DIR" "$XP_ADMIT_HOLDERS" "$_xat_tok" "$_xat_ns"; then
                _XP_ADMIT_MINE=1; _XP_ADMIT_TOK=$_xat_tok; _XP_ADMIT_SLEPT=$_xat_i
                return 0
            fi
        else
            if mkdir "$XP_ADMIT_DIR" 2>/dev/null; then
                if printf '%s\n' "$$" > "$XP_ADMIT_DIR/pid" 2>/dev/null && printf '%s\n' "$_xat_tok" > "$XP_ADMIT_DIR/tok" 2>/dev/null; then
                    _XP_ADMIT_MINE=1; _XP_ADMIT_TOK=$_xat_tok; _XP_ADMIT_SLEPT=$_xat_i
                    return 0
                fi
                _XP_ADMIT_SEQ=$((${_XP_ADMIT_SEQ:-0}+1))
                _xat_fl="$XP_ADMIT_DIR.fail.$$.$_XP_ADMIT_SEQ"
                mv "$XP_ADMIT_DIR" "$_xat_fl" 2>/dev/null && rm -rf "$_xat_fl" 2>/dev/null
            fi
        fi
        if [ "$_xat_i" -ge "$_xat_max" ]; then _XP_ADMIT_SLEPT=$_xat_i; return 2; fi
        sleep 1
        _xat_i=$((_xat_i+1))
    done
}
_xp_file_md5() {   # <path> -> exact 32-hex md5 on stdout; non-zero on read/hash failure
    _xfm_out=$(md5sum < "$1" 2>/dev/null) || return 1
    _xfm_h=${_xfm_out%% *}
    case "$_xfm_h" in
        [0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f])
            printf '%s\n' "$_xfm_h"; return 0 ;;
    esac
    return 1
}
_xp_stat_sig() {   # <path> -> dev:ino:size:mtime:ctime if older than racy current second, else empty (force fresh hash)
    _xss_s=$(stat -L -c '%d:%i:%s:%Y:%Z' "$1" 2>/dev/null) || return 1
    _xss_now=$(date +%s 2>/dev/null)
    case "$_xss_now" in ''|*[!0-9]*) return 1 ;; esac
    _xss_c=${_xss_s##*:}
    _xss_r=${_xss_s%:*}
    _xss_m=${_xss_r##*:}
    case "$_xss_m:$_xss_c" in *[!0-9:]*) return 1 ;; esac
    # Racy-second guard: files modified in the current/previous second can change content with
    # identical 1s mtime/ctime and size, so bypass memoization and re-hash.
    [ "$_xss_m" -lt $((_xss_now - 1)) ] && [ "$_xss_c" -lt $((_xss_now - 1)) ] || return 1
    printf '%s\n' "$_xss_s"
}
_xp_engine_stamp_set() {   # <pinned binary path> [fresh] -> sets _XP_STAMP_OUT; memoized in caller shell
    _XP_STAMP_OUT=''
    [ -x "$1" ] || return 1
    _xes_dir=$(xp_asset_dir "$1")
    _xes_skey=''
    if [ "${2:-}" != fresh ]; then
        _xes_sb=$(_xp_stat_sig "$1")
        if [ -n "$_xes_sb" ]; then
            _xes_skey="$1|$_xes_sb"
            for _xes_a in "$_xes_dir"/geoip.dat "$_xes_dir"/geosite.dat; do
                if [ -f "$_xes_a" ]; then
                    _xes_sa=$(_xp_stat_sig "$_xes_a")
                    [ -n "$_xes_sa" ] || { _xes_skey=''; break; }
                    _xes_skey="$_xes_skey|$_xes_sa"
                else
                    _xes_skey="$_xes_skey|absent"
                fi
            done
        fi
        if [ -n "$_xes_skey" ] && [ "$_xes_skey" = "$_XP_STAMP_KEY" ] && [ -n "$_XP_STAMP_VAL" ]; then
            _XP_STAMP_OUT=$_XP_STAMP_VAL
            return 0
        fi
    fi
    _xes_bh=$(_xp_file_md5 "$1") || return 1
    _xes_acc="bin	$_xes_bh"
    for _xes_a in "$_xes_dir"/geoip.dat "$_xes_dir"/geosite.dat; do
        if [ -f "$_xes_a" ]; then
            _xes_ah=$(_xp_file_md5 "$_xes_a") || return 1
            _xes_acc="$_xes_acc
${_xes_a##*/}	$_xes_ah"
        else
            _xes_acc="$_xes_acc
${_xes_a##*/}	absent"
        fi
    done
    _xes_out=$(printf '%s\n' "$_xes_acc" | md5sum 2>/dev/null) || return 1
    _xes_h=${_xes_out%% *}
    case "$_xes_h" in
        [0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f])
            _XP_STAMP_KEY=$_xes_skey; _XP_STAMP_VAL=$_xes_h; _XP_STAMP_OUT=$_xes_h
            return 0 ;;
    esac
    return 1
}
xp_engine_stamp() {   # <pinned binary path> [fresh] -> digest of binary + asset files in its dir
    _xp_engine_stamp_set "$@" && printf '%s\n' "$_XP_STAMP_OUT"
}
_xp_cache_private() {   # check|create — private owner-only (700) directory, matching xray-transport.sh::xray_redir_private
    _xcp_dir=$(dirname "$XP_VERIFIED_CACHE")
    _xcp_uid=${XP_CACHE_UID:-$(id -u 2>/dev/null)}
    case "$_xcp_uid" in ''|*[!0-9]*) return 1 ;; esac
    if [ "$1" = create ] && [ ! -e "$_xcp_dir" ]; then
        ( umask 077; mkdir "$_xcp_dir" ) 2>/dev/null || return 1
    fi
    [ ! -L "$_xcp_dir" ] && [ -d "$_xcp_dir" ] && [ "$(stat -c '%u %a' "$_xcp_dir" 2>/dev/null)" = "$_xcp_uid 700" ]
}
xp_verified_has() {   # <engine-stamp> <profile-md5>
    [ -n "$1" ] && [ -n "$2" ] || return 1
    _xp_cache_private check || return 1
    _xvh_uid=${XP_CACHE_UID:-$(id -u 2>/dev/null)}
    [ ! -L "$XP_VERIFIED_CACHE" ] && [ -f "$XP_VERIFIED_CACHE" ] && [ "$(stat -c '%u' "$XP_VERIFIED_CACHE" 2>/dev/null)" = "$_xvh_uid" ] || return 1
    grep -qxF "$1	$2" "$XP_VERIFIED_CACHE" 2>/dev/null
}
xp_verified_put() {   # <engine-stamp> <profile-md5> (called while holding XP_ADMIT_DIR)
    [ -n "$1" ] && [ -n "$2" ] || return 0
    _xp_cache_private create || return 0
    xp_verified_has "$1" "$2" && return 0
    _xvp_uid=${XP_CACHE_UID:-$(id -u 2>/dev/null)}
    _xvp_entry="$1	$2"
    _xvp_next=$(
        if [ ! -L "$XP_VERIFIED_CACHE" ] && [ -f "$XP_VERIFIED_CACHE" ] && [ "$(stat -c '%u' "$XP_VERIFIED_CACHE" 2>/dev/null)" = "$_xvp_uid" ]; then
            grep -E "^$1	[0-9a-f]{32}\$" "$XP_VERIFIED_CACHE" 2>/dev/null | tail -n 511
        fi
        printf '%s\n' "$_xvp_entry"
    )
    if command -v lbl_commit >/dev/null 2>&1; then
        ( umask 077; lbl_commit "$XP_VERIFIED_CACHE" "$_xvp_next" ) 2>/dev/null || :
    else
        ( umask 077; printf '%s\n' "$_xvp_next" > "$XP_VERIFIED_CACHE.new.$$" && mv -f "$XP_VERIFIED_CACHE.new.$$" "$XP_VERIFIED_CACHE" ) 2>/dev/null || :   # write-blind: fallback when label-lib is absent
    fi
}
_xp_oom_match() {
    printf '%s\n' "$1" | grep -qE '^(fatal error: (runtime: )?out of memory|fatal error: cannot allocate memory|runtime: out of memory:)([[:space:]]|$)'
}
_xp_scan_oom() {   # stdin = fixed-chunk scan for Go runtime OOM headers -> 0 found, 1 not found
    _xso_nl='
'
    _xso_bol=1; _xso_carry=''; _xso_found=1
    while :; do
        _xso_chunk=$(dd bs=4096 count=1 2>/dev/null | tr '\000' ' '; printf x)
        _xso_chunk=${_xso_chunk%x}
        [ -n "$_xso_chunk" ] || break
        [ "$_xso_found" != 0 ] || continue
        if [ "$_xso_bol" = 0 ]; then
            case "$_xso_chunk" in
                *"$_xso_nl"*) _xso_chunk=${_xso_chunk#*"$_xso_nl"}; _xso_bol=1; _xso_carry='' ;;
                *) continue ;;
            esac
        fi
        _xso_buf="$_xso_carry$_xso_chunk"
        case "$_xso_buf" in
            *"$_xso_nl"*)
                _xso_head=${_xso_buf%"$_xso_nl"*}
                _xso_tail=${_xso_buf##*"$_xso_nl"}
                if [ -n "$_xso_head" ] && _xp_oom_match "$_xso_head"; then _xso_found=0; continue; fi
                if [ "${#_xso_tail}" -le 128 ]; then
                    _xso_carry=$_xso_tail; _xso_bol=1
                else
                    if _xp_oom_match "$_xso_tail"; then _xso_found=0; fi
                    _xso_carry=''; _xso_bol=0
                fi ;;
            *)
                if [ "${#_xso_buf}" -le 128 ]; then
                    _xso_carry=$_xso_buf; _xso_bol=1
                else
                    if _xp_oom_match "$_xso_buf"; then _xso_found=0; fi
                    _xso_carry=''; _xso_bol=0
                fi ;;
        esac
    done
    if [ "$_xso_found" != 0 ] && [ "$_xso_bol" = 1 ] && [ -n "$_xso_carry" ]; then
        if _xp_oom_match "$_xso_carry"; then _xso_found=0; fi
    fi
    return "$_xso_found"
}
xp_engine_crashed() {   # <exit-code> <oom-flag 0|1>
    case "$1" in 134|135|137|138|139) return 0 ;; esac
    [ "$1" = 2 ] && [ "${2:-0}" = 1 ]
}
_xp_admit_mark_sup() {   # <dir> <tok> <sup-pid> -> 0 published under flock/mlock for this exact generation
    _xp_load_daemon_lib
    if command -v daemon_admit_write >/dev/null 2>&1; then
        daemon_admit_write "$1" "$2" sup.pid "$3" 5
        return $?
    fi
    [ -d "$1" ] && [ "$(cat "$1/tok" 2>/dev/null)" = "$2" ] || return 1
    printf '%s\n' "$3" > "$1/sup.pid" 2>/dev/null
}
_xp_admit_write_if_tok() {   # <dir> <tok> <file> <val>
    _xp_load_daemon_lib
    if command -v daemon_admit_write >/dev/null 2>&1; then
        daemon_admit_write "$1" "$2" "$3" "$4" 0
        return $?
    fi
    [ -d "$1" ] && [ "$(cat "$1/tok" 2>/dev/null)" = "$2" ] || return 1
    printf '%s\n' "$4" > "$1/$3" 2>/dev/null
}
_xp_run_engine() {   # <bin> [args...] -> sets _XPR_RC, _XPR_OOM, _XPR_OOMGUARD (separate FD 3; bounded time & stderr; ash-safe)
    _xp_load_daemon_lib
    _xpr_bin=$1; shift
    _xpr_dir=$(xp_asset_dir "$_xpr_bin")
    _xpr_lim=${XP_TEST_TIMEOUT:-15}
    case "$_xpr_lim" in ''|*[!0-9]*|0) _xpr_lim=15 ;; esac
    _xpr_tok=${_XP_ADMIT_TOK:-}
    _xpr_tok_s=$(printf '%s' "$_xpr_tok" | tr -cd 'A-Za-z0-9._-')
    _xpr_admit=''; _xpr_done=''
    if [ -n "$_xpr_tok" ] && [ -d "$XP_ADMIT_DIR" ]; then
        _xpr_admit=$XP_ADMIT_DIR
        _xpr_done="$XP_ADMIT_DIR/done.$_xpr_tok_s"
    fi
    _XPR_RC=1; _XPR_OOM=0; _XPR_OOMGUARD=0
    _xpr_res=$(
        {
            {
                _xpr_pid=''; _xpr_tpid=''
                trap '[ -z "$_xpr_pid" ] || { if command -v proc_tree_kill >/dev/null 2>&1; then proc_tree_kill "$_xpr_pid" 1; else kill -KILL "$_xpr_pid" 2>/dev/null; fi; }; [ -z "$_xpr_tpid" ] || kill "$_xpr_tpid" 2>/dev/null; if [ -n "$_xpr_admit" ]; then _xp_admit_write_if_tok "$_xpr_admit" "$_xpr_tok" xray.pid ""; _xp_admit_write_if_tok "$_xpr_admit" "$_xpr_tok" sup.pid ""; fi' EXIT
                trap 'exit 1' TERM INT HUP PIPE
                # Hand admission retention to this supervisor BEFORE spawning xray so a dying CGI never
                # opens a race window before xray.pid is published.
                if [ -n "$_xpr_admit" ]; then
                    _xpr_sup=$(exec sh -c 'echo $PPID' 2>/dev/null)
                    case "$_xpr_sup" in ''|*[!0-9]*) _xpr_sup='' ;; esac
                    if [ -z "$_xpr_sup" ] || ! _xp_admit_mark_sup "$_xpr_admit" "$_xpr_tok" "$_xpr_sup"; then
                        printf 'supfail=1\n' >&3
                        exit 1
                    fi
                fi
                # Right before exec, run daemon-lib.sh::go_test_oom_arm (ONE helper shared with xray-test.sh); any failure on a
                # relaxed grant reports oomguard=1 on FD 3 and aborts without exec. Close FD 3 before exec so xray never sees it.
                (
                    if command -v go_test_oom_arm >/dev/null 2>&1; then
                        go_test_oom_arm "${_XP_RELAXED:-0}" || { printf 'oomguard=1\n' >&3; exit 126; }
                    elif [ "${_XP_RELAXED:-0}" = 1 ]; then
                        printf 'oomguard=1\n' >&3; exit 126
                    fi
                    exec 3>&-
                    XRAY_LOCATION_ASSET="$_xpr_dir" exec env ${_XP_GML:-} "$_xpr_bin" "$@" </dev/null >/dev/null
                ) &
                _xpr_pid=$!
                if [ -n "$_xpr_admit" ]; then
                    _xp_admit_write_if_tok "$_xpr_admit" "$_xpr_tok" xray.pid "$_xpr_pid" || :
                fi
                (
                    _ts=''; _tw=0
                    trap '[ -z "$_ts" ] || kill "$_ts" 2>/dev/null' EXIT
                    trap 'exit 0' TERM INT
                    while [ "$_tw" -lt "$_xpr_lim" ]; do
                        kill -0 "$_xpr_pid" 2>/dev/null || exit 0
                        sleep 1 3>&- &
                        _ts=$!
                        wait "$_ts" 2>/dev/null || exit 0
                        _ts=''
                        _tw=$((_tw+1))
                    done
                    kill -0 "$_xpr_pid" 2>/dev/null || exit 0
                    # Ignore TERM once timeout has fired so parent's kill cannot interrupt proc_tree_kill;
                    # zero filesystem writes here so EROFS/ENOSPC can never abort timeout enforcement.
                    trap '' TERM
                    printf 'timeout=1\n' >&3
                    if command -v proc_tree_kill >/dev/null 2>&1; then
                        proc_tree_kill "$_xpr_pid" 1 3>&-
                    else
                        kill -KILL "$_xpr_pid" 2>/dev/null
                    fi
                ) </dev/null >/dev/null 2>&1 &
                _xpr_tpid=$!
                wait "$_xpr_pid" 2>/dev/null; _xpr_c=$?
                _xpr_pid=''
                kill "$_xpr_tpid" 2>/dev/null || :
                wait "$_xpr_tpid" 2>/dev/null || :
                _xpr_tpid=''
                if [ -n "$_xpr_admit" ]; then
                    _xp_admit_write_if_tok "$_xpr_admit" "$_xpr_tok" xray.pid "" || :
                    _xp_admit_write_if_tok "$_xpr_admit" "$_xpr_tok" "done.$_xpr_tok_s" "1" || :
                    _xp_admit_write_if_tok "$_xpr_admit" "$_xpr_tok" sup.pid "" || :
                fi
                printf 'rc=%s\n' "$_xpr_c" >&3
            } 2>&1 | {
                # Preserve the pipe read end on FD 4 and explicitly pass <&4 to the background scanner:
                # POSIX / BusyBox ash redirects stdin of `cmd &` to /dev/null unless explicitly redirected.
                {
                    _xp_scan_oom <&4 4<&- &
                    _xpr_spid=$!
                    (
                        _ss=''
                        trap '[ -z "$_ss" ] || kill "$_ss" 2>/dev/null' EXIT
                        trap 'exit 0' TERM INT
                        _sw=0; _sd=0
                        while [ "$_sw" -lt $(( _xpr_lim + 2 + XP_DRAIN_SECS )) ]; do
                            sleep 1 &
                            _ss=$!
                            wait "$_ss" 2>/dev/null || exit 0
                            _ss=''
                            _sw=$((_sw+1))
                            # The engine is gone: its output is already in the pipe, and the scanner ends by itself at EOF. Only a
                            # descendant that kept stderr open holds it, so give the scanner time to DRAIN before the kill: one tick
                            # is too short on a loaded machine and turned an OOM into «Xray rejected the config» (1.6.1 release run).
                            if [ -n "$_xpr_done" ] && [ -f "$_xpr_done" ]; then
                                _sd=$((_sd+1)); [ "$_sd" -le "$XP_DRAIN_SECS" ] || break
                            fi
                        done
                        if command -v proc_tree_kill >/dev/null 2>&1; then
                            proc_tree_kill "$_xpr_spid" 1
                        else
                            kill -KILL "$_xpr_spid" 2>/dev/null
                        fi
                    ) </dev/null >/dev/null 2>&1 3>&- 4<&- &
                    _xpr_stpid=$!
                    wait "$_xpr_spid" 2>/dev/null; _xpr_so=$?
                    kill "$_xpr_stpid" 2>/dev/null || :
                    wait "$_xpr_stpid" 2>/dev/null || :
                    printf 'oom=%s\n' "$_xpr_so" >&3
                } 4<&0
            } >/dev/null
        } 3>&1
    )
    _xpr_rc=''; _xpr_oom=1; _xpr_to=0; _xpr_sf=0; _xpr_og=0
    for _xpr_line in $_xpr_res; do
        case "$_xpr_line" in
            supfail=1)  _xpr_sf=1 ;;
            oomguard=1) _xpr_og=1 ;;
            timeout=1)  _xpr_to=1 ;;
            rc=[0-9]*)  _xpr_rc=${_xpr_line#rc=} ;;
            oom=0)      _xpr_oom=0 ;;
        esac
    done
    _xpr_res=
    if [ "$_xpr_og" = 1 ]; then
        _XPR_RC=126; _XPR_OOM=0; _XPR_OOMGUARD=1
    elif [ "$_xpr_sf" = 1 ]; then
        _XPR_RC=125; _XPR_OOM=0
    elif [ "$_xpr_to" = 1 ]; then
        _XPR_RC=124; _XPR_OOM=0
    else
        case "$_xpr_rc" in ''|*[!0-9]*) _XPR_RC=1 ;; *) _XPR_RC=$_xpr_rc ;; esac
        if [ "$_xpr_oom" = 0 ]; then _XPR_OOM=1; else _XPR_OOM=0; fi
    fi
}
# Run the test engine after xp_ram_room granted admission. If the child's pre-exec OOM guard refused a relaxed grant
# (_XPR_OOMGUARD=1), drop the relaxed lease and re-admit strictly (GO_NO_RELAX=1); return 1 if strict admission declines.
_xp_run_engine_admitted() {   # <bin> [args...]
    _xp_run_engine "$@"
    if [ "$_XPR_OOMGUARD" = 1 ]; then
        if command -v go_release >/dev/null 2>&1; then go_release; fi
        _XP_GML=''; _XP_RELAXED=0
        _xra_rc=0; GO_NO_RELAX=1; xp_ram_room || _xra_rc=$?; GO_NO_RELAX=0
        [ "$_xra_rc" = 0 ] || return 1
        _xp_run_engine "$@"
    fi
    if command -v go_release >/dev/null 2>&1; then go_release; fi
    _XP_GML=''; _XP_RELAXED=0
    return 0
}
xp_verify_file() {   # <pinned binary path> <already-sanitized .json> [keep] -> 0 verified by current engine, 1 not verified/unavailable
    [ -x "$1" ] && [ -f "$2" ] || return 1
    _xvf_md5=$(_xp_file_md5 "$2") || return 1
    xp_admit_take || return 1
    if [ ! -x "$1" ]; then xp_admit_drop; return 1; fi
    _xvf_stamp=''; if _xp_engine_stamp_set "$1"; then _xvf_stamp=$_XP_STAMP_OUT; fi
    if [ -n "$_xvf_stamp" ] && xp_verified_has "$_xvf_stamp" "$_xvf_md5"; then
        [ "${3:-}" = keep ] || xp_admit_drop
        return 0
    fi
    if ! xp_ram_room || ! _xp_run_engine_admitted "$1" run -test -c "$2"; then xp_admit_drop; return 1; fi
    _xvf_stamp2=''; if _xp_engine_stamp_set "$1" fresh; then _xvf_stamp2=$_XP_STAMP_OUT; fi
    if [ "$_XPR_RC" = 0 ] && [ -n "$_xvf_stamp" ] && [ "$_xvf_stamp" = "$_xvf_stamp2" ]; then
        xp_verified_put "$_xvf_stamp" "$_xvf_md5"
        [ "${3:-}" = keep ] || xp_admit_drop
        return 0
    fi
    xp_admit_drop; return 1
}
xp_prepare() {   # <source> <private .json destination> <pinned binary path>
    XP_REASON='невалидный JSON (проверьте скобки и запятые)'
    XP_UNSUPPORTED=0
    XP_GEO_REMOVED=0
    XP_TEST_SKIPPED=0
    XP_SKIP_REASON=''
    XP_TIMED_OUT=0
    XP_ENGINE_STAMP=''
    XP_PREPARED_DOC=; XP_PREPARED_ENDPOINTS=
    _XP_ADMIT_SLEPT=0
    _xpp_doc=$(xp_runtime "$1" 10808 '' geo) || {
        if [ "$?" = 42 ]; then XP_REASON=$(xp_geo_reason); fi
        return 1
    }
    _xpp_nl='
'
    (umask 077; printf '%s\n' "${_xpp_doc#*"$_xpp_nl"}" > "$2") || return 1
    if xp_file_unsupported_transport "$2"; then
        XP_UNSUPPORTED=1; XP_REASON=$(xp_h2_reason); return 1
    fi
    XP_REASON='не найден адрес прокси-сервера'
    # Identity, display label and cache rows reuse the graph that passed validation.
    XP_PREPARED_DOC=$(xp_object "${_xpp_doc#*"$_xpp_nl"}")
    XP_PREPARED_ENDPOINTS=$(xp_endpoints "$2" "$XP_PREPARED_DOC")
    [ -n "$XP_PREPARED_ENDPOINTS" ] || return 1
    XP_REASON='Xray отклонил конфиг (run -test)'
    if [ -x "$3" ]; then
        _xpp_md5=$(_xp_file_md5 "$2") || _xpp_md5=''
        if ! xp_admit_take; then
            XP_TEST_SKIPPED=1
            XP_SKIP_REASON='busy'
        elif [ ! -x "$3" ]; then
            xp_admit_drop
            XP_TEST_SKIPPED=1
            XP_SKIP_REASON='nobin'
        else
            _xpp_stamp=''; if _xp_engine_stamp_set "$3"; then _xpp_stamp=$_XP_STAMP_OUT; fi
            if [ -n "$_xpp_stamp" ] && [ -n "$_xpp_md5" ] && xp_verified_has "$_xpp_stamp" "$_xpp_md5"; then
                XP_ENGINE_STAMP=$_xpp_stamp
                xp_admit_drop
            elif [ "${XP_NO_SPAWN:-0}" = 1 ]; then
                xp_admit_drop
                XP_TEST_SKIPPED=1
                XP_SKIP_REASON=${XP_NO_SPAWN_REASON:-ram}
            elif ! xp_ram_room || ! _xp_run_engine_admitted "$3" run -test -c "$2"; then
                xp_admit_drop
                XP_TEST_SKIPPED=1
                XP_SKIP_REASON='ram'
            else
                if [ "$_XPR_RC" = 125 ]; then
                    xp_admit_drop
                    XP_TEST_SKIPPED=1
                    XP_SKIP_REASON='busy'
                else
                    _xpp_stamp2=''; if _xp_engine_stamp_set "$3" fresh; then _xpp_stamp2=$_XP_STAMP_OUT; fi
                    if [ -z "$_xpp_stamp" ] || [ "$_xpp_stamp" != "$_xpp_stamp2" ]; then
                        xp_admit_drop
                        XP_TEST_SKIPPED=1
                        if [ ! -x "$3" ]; then XP_SKIP_REASON='nobin'; else XP_SKIP_REASON='busy'; fi
                    elif [ "$_XPR_RC" = 0 ]; then
                        [ -z "$_xpp_md5" ] || xp_verified_put "$_xpp_stamp" "$_xpp_md5"
                        XP_ENGINE_STAMP=$_xpp_stamp
                        xp_admit_drop
                    elif xp_engine_crashed "$_XPR_RC" "$_XPR_OOM"; then
                        xp_admit_drop
                        XP_TEST_SKIPPED=1
                        if [ "$_XPR_RC" = 2 ] && [ "$_XPR_OOM" = 1 ]; then XP_SKIP_REASON='oom'
                        else XP_SKIP_REASON='crash'; fi
                    elif [ "$_XPR_RC" = 124 ]; then
                        xp_admit_drop
                        XP_TIMED_OUT=1
                        XP_REASON='тайм-аут проверки Xray (run -test)'
                        return 1
                    else
                        xp_admit_drop
                        return 1
                    fi
                fi
            fi
        fi
    else
        XP_TEST_SKIPPED=1
        XP_SKIP_REASON='nobin'
    fi
    XP_GEO_REMOVED=${_xpp_doc%%"$_xpp_nl"*}
    XP_REASON=''
}
# One answer for pool endpoint consumers. "usable" is an offline admission
# hint, never a health verdict: a numeric or cached member merits a startup
# attempt even after another candidate proved DNS dead. "ips" trusts only
# seeds for THIS profile's hosts, not a previous carrier's leftover snippet.
xp_members() {   # <config> endpoints|hosts|usable|ips [seed file] [shared]
    case "$2" in
        endpoints) xp_endpoints "$1" ;;
        hosts) xp_endpoints "$1" | cut -f1 | sort -u ;;
        ips)
            xp_members "$1" hosts | while IFS= read -r _xpm_host; do
                seed_ipv4_rows "$_xpm_host" "${3:-}" "${4:-}"
            done | sort -u ;;
        usable)
            xp_members "$1" hosts | while IFS= read -r _xpm_host; do
                if printf '%s\n' "$_xpm_host" | grep -qE '^([0-9]{1,3}\.){3}[0-9]{1,3}$'; then
                    printf '%s\n' "$_xpm_host"
                else
                    case "$_xpm_host" in *:*) printf '%s\n' "$_xpm_host"; continue ;; esac
                    if command -v seed_cache_get >/dev/null 2>&1; then
                        _xpm_cached=$(seed_cache_get "$_xpm_host")
                        [ -z "$_xpm_cached" ] || printf '%s\n' "$_xpm_host"
                    fi
                fi
            done | sort -u ;;
        *) return 1 ;;
    esac
}
xp_meta_values() {  # protocol, address, flow, network, security, SNI, fingerprint
    printf 'K\tprotocol\t%s\nK\taddress\t%s\nK\tflow\t%s\nK\tnetwork\t%s\nK\tsecurity\t%s\nK\tserverName\t%s\nK\tfingerprint\t%s\n' "$@"
}
