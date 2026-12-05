##! Metatron Zeek site policy: 10-package NDR suite + passive PQC wire telemetry.
##! Loaded on ids-stack (ens19 mirror) and home-gateway-stack (tailscale0 L3 TUN).

# Load all zkg-installed packages (JA4+/JA4D, Community ID, Long Connections,
# mDNS, SSDP, HASSH, BZAR, Spicy WireGuard/OpenVPN/IPsec, XOR-EXE, ARP).
@load packages

# Core protocol telemetry needed for passive non-PQC wire detection & IoT NDR.
@load base/protocols/ssl
@load base/protocols/ssh
@load base/protocols/dhcp
@load base/files/x509
@load policy/protocols/conn/community-id-logging
@load policy/protocols/ssl/log-hostcerts-only
@load policy/protocols/ssl/ssl-log-ext
@load policy/protocols/ssh/detect-bruteforcing

# Match Suricata's community-id-seed (0) for 1:1 flow correlation.
redef CommunityID::seed = 0;

# Emit intermediate conn_long records before long-lived C2/reverse-shells close.
redef LongConnection::default_durations = LongConnection::Durations(
    10min, 30min, 1hr, 6hr, 12hr, 24hr
);

# Ensure full SSH KEX/cipher/MAC/host-key algorithms are always logged in ssh.log
# (passive non-PQC SSH downgrade detection, e.g. catching classical ecdh-sha2-nistp256).
redef SSH::disable_analyzer_after_detection = F;

# Zeek 7.2 natively maps IANA TLS 1.3 post-quantum hybrid & pure ML-KEM named
# groups (MLKEM512/768/1024, X25519MLKEM768, SecP256r1MLKEM768,
# SecP384r1MLKEM1024, X25519Kyber768Draft00) in SSL::ec_curves.

# Propagate community_id into ssl.log and ssh.log for direct ClickHouse joins
# against zeek.conn, suricata.alert, and suricata.tls.
redef record SSL::Info += {
    community_id: string &log &optional;
};

redef record SSH::Info += {
    community_id: string &log &optional;
};

event ssl_established(c: connection) &priority=-5
{
    if ( c?$ssl && c?$conn && c$conn?$community_id )
        c$ssl$community_id = c$conn$community_id;
}

event ssh_auth_attempted(c: connection, authenticated: bool) &priority=-5
{
    if ( c?$ssh && c?$conn && c$conn?$community_id )
        c$ssh$community_id = c$conn$community_id;
}

event connection_state_remove(c: connection) &priority=5
{
    if ( c?$conn && c$conn?$community_id )
    {
        if ( c?$ssl && ! c$ssl?$community_id )
            c$ssl$community_id = c$conn$community_id;
        if ( c?$ssh && ! c$ssh?$community_id )
            c$ssh$community_id = c$conn$community_id;
    }
}

# Surface rogue VPN/exfil tunnels initiated from IoT (VLAN 6) or Guest (VLAN 7).
module MetatronVPN;

export {
    redef enum Notice::Type += {
        Rogue_VPN_From_Untrusted_VLAN
    };

    const untrusted_vlans: set[subnet] = {
        10.0.6.0/24,
        10.0.7.0/24,
    } &redef;

    const vpn_services: set[string] = {
        "wireguard",
        "openvpn",
        "ipsec",
        "ike",
        "esp",
    } &redef;
}

event connection_state_remove(c: connection) &priority=-5
{
    if ( c$id$orig_h !in untrusted_vlans )
        return;

    for ( svc in c$service )
    {
        if ( to_lower(svc) in vpn_services )
        {
            NOTICE([
                $note=Rogue_VPN_From_Untrusted_VLAN,
                $conn=c,
                $msg=fmt("Untrusted VLAN host %s initiated %s tunnel to %s:%s",
                         c$id$orig_h, svc, c$id$resp_h, c$id$resp_p),
                $sub=svc,
                $identifier=cat(c$id$orig_h, c$id$resp_h, svc)
            ]);
            break;
        }
    }
}
