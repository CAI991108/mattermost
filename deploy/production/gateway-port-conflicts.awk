BEGIN {
    FS = "\t"
}

$2 == "iuin-gateway" {
    next
}

{
    binding_count = split($3, bindings, /,[[:space:]]*/)
    for (binding_index = 1; binding_index <= binding_count; binding_index++) {
        binding = bindings[binding_index]
        if (binding !~ /->/) {
            continue
        }

        host_endpoint = binding
        sub(/->.*/, "", host_endpoint)
        gsub(/^[[:space:]]+|[[:space:]]+$/, "", host_endpoint)

        if (host_endpoint ~ /\]:[0-9]+$/) {
            address = host_endpoint
            sub(/\]:[0-9]+$/, "]", address)
            port = host_endpoint
            sub(/^.*\]:/, "", port)
        } else if (host_endpoint ~ /:[0-9]+$/) {
            address = host_endpoint
            sub(/:[0-9]+$/, "", address)
            port = host_endpoint
            sub(/^.*:/, "", port)
        } else if (host_endpoint ~ /^[0-9]+$/) {
            address = ""
            port = host_endpoint
        } else {
            continue
        }

        if ((port == 80 || port == 443) \
            && (address == "" || address == "*" || address == "0.0.0.0" \
                || address == "::" || address == "[::]" || address == bind_address)) {
            print $2 " (" $1 ")"
            next
        }
    }
}
