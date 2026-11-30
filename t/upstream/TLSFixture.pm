package TLSFixture;

use strict;
use warnings;
use File::Temp qw(tempdir);

sub generate {
    my $dir = tempdir(TMPDIR => 1, CLEANUP => 1);
    my @req = ('openssl', 'req', '-newkey', 'ec', '-pkeyopt', 'ec_paramgen_curve:P-256', '-nodes');
    system(@req, '-x509', '-days', '1', '-subj', '/CN=Test CA',
           '-addext', 'basicConstraints=critical,CA:TRUE',
           '-keyout', "$dir/ca.key", '-out', "$dir/ca.crt") == 0 or die "create test CA";

    for my $role (qw(server client)) {
        my $subject = $role eq 'server' ? '/CN=example.com'
                    : '/C=US/ST=California/O=OpenResty/CN=foo@example.com';
        system(@req, '-subj', $subject, '-keyout', "$dir/$role.key",
               '-out', "$dir/$role.csr") == 0 or die "create $role CSR";

        open my $ext, '>', "$dir/$role.ext" or die $!;
        print {$ext} "basicConstraints=CA:FALSE\nextendedKeyUsage=${role}Auth\n";
        print {$ext} "subjectAltName=DNS:example.com,IP:127.0.0.1,IP:127.0.0.2\n" if $role eq 'server';
        close $ext or die $!;

        system('openssl', 'x509', '-req', '-days', '1', '-in', "$dir/$role.csr",
               '-CA', "$dir/ca.crt", '-CAkey', "$dir/ca.key", '-CAcreateserial',
               '-extfile', "$dir/$role.ext", '-out', "$dir/$role.crt") == 0 or die "sign $role CSR";
    }
    return $dir;
}

1;
