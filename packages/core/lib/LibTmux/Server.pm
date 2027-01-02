package LibTmux::Server;
use v5.44;
use Scalar::Util qw(blessed);
use File::Spec;
use Time::HiRes qw(time clock_gettime CLOCK_MONOTONIC);
use JSON::PP    ();
use POSIX       ();
use LibTmux;
use LibTmux::Operation;
use LibTmux::Transport;
use LibTmux::Codec;
use LibTmux::Schema;
use LibTmux::Snapshot;
use LibTmux::Filter;
use LibTmux::Program;
use LibTmux::X;

sub new ($class, %args) {
    my %allowed = map { $_ => 1 }
        qw(executable socket_name socket_path config_file timeout max_output env);
    LibTmux::X::InvalidArgument->throw(message => "unknown server option $_")
        for grep { !$allowed{$_} } keys %args;
    LibTmux::X::InvalidArgument->throw(
        message => 'socket_name and socket_path are exclusive')
        if exists($args{socket_name}) && exists($args{socket_path});
    for my $key (qw(executable socket_name socket_path config_file)) {
        next unless exists $args{$key};
        LibTmux::X::InvalidArgument->throw(
            message => "$key must be a nonempty NUL-free scalar")
            if !defined($args{$key})
            || ref($args{$key})
            || !length($args{$key})
            || $args{$key} =~ /\0/;
    }
    my $default_timeout    = !defined $args{timeout};
    my $default_max_output = !defined $args{max_output};
    %args = LibTmux::Transport->_configuration(%args);
    $args{env} = {%{$args{env}}};
    if (!exists($args{socket_name}) && !exists($args{socket_path})) {
        my $env_value = sub ($name) {
            exists $args{env}{$name} ? $args{env}{$name} : $ENV{$name};
        };
        my $env_path = $env_value->('LIBTMUX_SOCKET_PATH');
        my $env_name = $env_value->('LIBTMUX_SOCKET');
        if (defined($env_path) && $env_path =~ /\S/) {
            LibTmux::X::InvalidArgument->throw(message =>
                    'LIBTMUX_SOCKET_PATH must be a nonempty NUL-free scalar')
                if $env_path =~ /\0/;
            $args{socket_path} = $env_path;
        }
        elsif (defined($env_name) && $env_name =~ /\S/) {
            LibTmux::X::InvalidArgument->throw(
                message => 'LIBTMUX_SOCKET must be a nonempty NUL-free scalar')
                if $env_name =~ /\0/;
            $args{socket_name} = $env_name;
        }
        else {
            my ($tmux_path) = split /,/, ($env_value->('TMUX') // ''), 2;
            if (defined($tmux_path) && $tmux_path =~ /\S/) {
                LibTmux::X::InvalidArgument->throw(message =>
                        'TMUX socket path must be a nonempty NUL-free scalar')
                    if $tmux_path =~ /\0/;
                $args{socket_path} = $tmux_path;
            }
        }
    }
    LibTmux::X::InvalidArgument->throw(
        message => 'socket name cannot contain a slash')
        if exists($args{socket_name}) && $args{socket_name} =~ m!/!;
    $args{socket_path} = File::Spec->rel2abs($args{socket_path})
        if exists $args{socket_path};
    $args{executable} //= 'tmux';
    $args{timeout}    //= 5;
    $args{max_output} //= 8 * 1024 * 1024;
    $args{_default_timeout}    = $default_timeout;
    $args{_default_max_output} = $default_max_output;
    return bless \%args, $class;
}

sub _now () { clock_gettime(CLOCK_MONOTONIC) }

sub _prefix ($self) {
    my @argv = ($self->{executable});
    push @argv, ('-S', $self->{socket_path}) if exists $self->{socket_path};
    push @argv, ('-L', $self->{socket_name}) if exists $self->{socket_name};
    push @argv, ('-f', $self->{config_file}) if exists $self->{config_file};
    return @argv;
}

sub _process_op ($self, $argv, %options) {
    LibTmux::Operation->request(
        argv          => $argv,
        timeout       => $self->{timeout},
        max_output    => $self->{max_output},
        env           => {%{$self->{env}}},
        _unblock_chld => true,
        %options
    );
}

sub _literal_args ($argv) {
    LibTmux::X::InvalidArgument->throw(
        message => 'argv must be a nonempty array')
        unless ref($argv) eq 'ARRAY' && @$argv;
    for (@$argv) {
        LibTmux::X::InvalidArgument->throw(
            message => 'arguments must be defined NUL-free scalars')
            if !defined($_) || ref($_) || /\0/;
    }
    return map { my $value = "$_"; $value =~ s/;\z/\\;/; $value } @$argv;
}

# Library defaults must not kill a tmux client: on 3.5 to 3.7c a printing or
# failing run-shell hook ends the server when its client is gone. Chained and
# program record commands also wait up to 60 s under the default timeout so
# multi-command chains survive slow hooks.
sub _leave_opts ($self, %options) {
    my $keep  = delete $options{_keep_timeout};
    my $leave = $options{_leave} || $self->{_default_timeout};
    my $drain = $options{_drain} || $self->{_default_max_output};
    return (
        %options,
        ($leave ? (_leave => true) : ()),
        ($drain ? (_drain => true) : ()),
        (
            !$keep && $self->{_default_timeout} && !exists $options{timeout}
            ? (timeout => 60)
            : ()
        ),
    );
}

sub _raw_op ($self, $argv, %options) {

    # Preserve framing bytes even when the caller's locale is not UTF-8.
    $self->_process_op(
        [$self->_prefix, '-u', _literal_args($argv)],
        $self->_leave_opts(%options, _keep_timeout => true)
    );
}

sub _checked ($self, $operation) {
    $operation->then(
        sub ($result) {
            unless ($result->success) {
                my $message = $result->stderr;
                $message =~ s/\n\z//;
                my $type =
                    $message =~
/no server running|server exited unexpectedly|(?:failed to connect|error connecting to).*(?:No such file or directory|Connection refused)/s
                    ? 'LibTmux::X::NoServer'
                    : 'LibTmux::X::Command';
                $type = 'LibTmux::X::NoSuchTarget'
                    if $message =~
/can't find (?:pane|window|session|client)|no such (?:pane|window|session|client)/;
                $type->throw(
                    message    => $message || 'tmux command failed',
                    result     => $result,
                    dispatched => true
                );
            }
            return $result;
        }
    );
}

sub _cmd_op ($self, $argv, %options) {
    $self->_checked($self->_raw_op($argv, %options));
}

# Several commands in one tmux call. Nothing else runs in the daemon between
# them, and the first that fails ends the call.
#
# The client of a kill-pane is never stopped. A hook of the user's can run a job
# after the removal, and from 3.5 to 3.7c tmux ends, with every session, when it
# prints what that job wrote, or that it failed, to a client that is gone.
# https://github.com/tmux/tmux/blob/3.7c/cmd-run-shell.c#L78-L105
sub _chain_op ($self, @commands) {
    my $removes = grep { $_->[0] eq 'kill-pane' } @commands;
    my @argv    = map  { (';', _literal_args($_)) } @commands;
    shift @argv;
    $self->_checked(
        $self->_process_op(
            [$self->_prefix, '-u', @argv],
            $self->_leave_opts($removes ? (_leave => true) : ())
        )
    );
}

sub at_least ($class, $version, $minimum) {
    LibTmux::Schema->_version_at_least($version, $minimum);
}

sub _binary_op ($self) {
    return LibTmux::Operation->value($self->{binary_version})
        if $self->{binary_version};
    return $self->_checked($self->_process_op([$self->{executable}, '-V']))
        ->then(
        sub ($result) {
            my $version = $result->stdout;
            $version =~ s/\s+\z//;
            my $floor = LibTmux::Schema->catalog->{minimum_tmux};
            LibTmux::X::Unsupported->throw(
                message => "tmux $floor or newer required; found $version")
                unless $self->at_least($version, $floor);
            $self->{binary_version} = $version;
            return $version;
        }
        );
}

# From 3.7 tmux stops expanding a format after 100 ms and prints what it has,
# so a busy host cuts rows off. A cut row is asked for again, up to this often.
# https://github.com/tmux/tmux/blob/3.7/format.c#L124-L125
my $ATTEMPTS = 10;

# One row whose last field is never empty in tmux, or undef where it was cut:
# with that field filled, tmux had time for all before it.
sub _whole ($line, @fields) {
    my $rows;
    try { $rows = LibTmux::Codec->decode($line, scalar @fields) }
    catch ($error) {
        return undef if blessed($error) && $error->isa('LibTmux::X::Codec');
        die $error;
    }
    return undef unless @$rows == 1 && length $rows->[0][-1];
    my %row;
    @row{@fields} = $rows->[0]->@*;
    return \%row;
}

# The first whole row among the lines of a reply.
sub _first_whole ($text, @fields) {
    for my $line (split /^/, $text) {
        my $row = _whole($line, @fields);
        return $row if $row;
    }
    return undef;
}

# What a tmux call printed, with the error where it exited with another code
# than 0. A hook of the user's runs in the call that sets it off: it can print
# into the reply and fail the call after its commands have all run. So what
# the reply holds tells whether they did.
sub _reply_op ($self, $operation) {
    return $operation->then(sub ($result) { return {text => $result->stdout} })
        ->catch(\&_failed);
}

# A failure without a result is no answer of tmux, but what a check found.
sub _failed ($error) {
    die $error
        unless blessed($error)
        && (grep { $error->isa("LibTmux::X::$_") }
        qw(Command NoSuchTarget NoServer))
        && $error->result;
    return {text => $error->result->stdout, error => $error};
}

# Whether to ask again after a reply without its whole record. tmux prints at
# least an empty line for a record it cut off, also when a hook fails the call.
# A failed call that printed nothing was refused.
sub _again ($reply, $left) {
    return true if $left > 1 && (!$reply->{error} || length $reply->{text});
    die $reply->{error} if $reply->{error};
    return false;
}

# A field is the name of a tmux variable, or a format of its own.
sub _format (@fields) {
    return join "\t", map { /#/ ? $_ : LibTmux::Codec->format($_) } @fields;
}

sub _record_op ($self, $target, $fields, $left = $ATTEMPTS) {
    return $self->_reply_op(
        $self->_cmd_op(
            ['display-message', '-p', '-t', $target, _format(@$fields)],
            $self->_leave_opts
        )
    )->then(
        sub ($reply) {
            my $row = _first_whole($reply->{text}, @$fields);
            return $row if $row;
            return $self->_record_op($target, $fields, $left - 1)
                if _again($reply, $left);
            LibTmux::X::Codec->throw(
                message => "tmux gave no whole record in $ATTEMPTS replies: "
                    . join(' ', @$fields));
        }
    );
}

sub _identity_op ($self, $left = $ATTEMPTS) {
    my @fields = qw(socket_path pid start_time version);
    my $format = LibTmux::Codec->format(@fields);
    return $self->_cmd_op(['display-message', '-p', $format],
        $self->_leave_opts)->then(
        sub ($result) {
            return {text => $result->stdout};
        }
        )->catch(\&_failed)->then(
        sub ($reply) {
            my $row = _first_whole($reply->{text}, @fields);
            return $self->_identity_op($left - 1)
                if !$row && _again($reply, $left);
            LibTmux::X::Codec->throw(
                message => 'expected one server identity row')
                unless $row;
            my %identity = %$row;
            LibTmux::X::Codec->throw(message => 'invalid daemon identity')
                unless $identity{pid} =~ /\A[1-9][0-9]*\z/
                && $identity{start_time} =~ /\A[0-9]+\z/
                && length $identity{socket_path};
            my $floor = LibTmux::Schema->catalog->{minimum_tmux};
            LibTmux::X::Unsupported->throw(
                message => "connected daemon is below tmux $floor")
                unless $self->at_least($identity{version}, $floor);
            $identity{server_id}  = $identity{socket_path};
            $identity{generation} = "$identity{pid}/$identity{start_time}";
            return \%identity;
        }
        );
}

sub _list_op ($self, $kind, $version) {
    my %commands = (
        session => ['list-sessions'],
        window  => ['list-windows', '-a'],
        pane    => ['list-panes',   '-a'],
        client  => ['list-clients']
    );
    LibTmux::X::InvalidArgument->throw(
        message => 'listing kind must be session/window/pane/client')
        unless $commands{$kind};
    my $schema = LibTmux::Schema->entity($kind)->{fields};
    my @keys   = sort grep {
               $schema->{$_}{source}
            && $self->at_least($version, $schema->{$_}{minimum})
    } keys %$schema;
    my @tokens = map { $schema->{$_}{source} } @keys;
    my %context =
        $kind eq 'window'
        ? (
        session_id    => 'session_id',
        window_index  => 'window_index',
        window_active => 'window_active'
        )
        : $kind eq 'pane' ? (
        session_id   => 'session_id',
        window_id    => 'window_id',
        window_index => 'window_index'
        )
        : $kind eq 'client' ? (session_id => 'session_id')
        :                     ();
    my @extra  = sort keys %context;
    my @all    = (@keys, @extra);
    my $format = LibTmux::Codec->format(@tokens, map { $context{$_} } @extra);
    return $self->_cmd_op([@{$commands{$kind}}, '-F', $format])->then(
        sub ($result) {
            my $rows = LibTmux::Codec->decode($result->stdout, scalar @all);
            my @out;
            for my $values (@$rows) {
                my %row;
                @row{@all} = @$values;
                for my $field (@keys) {
                    $row{$field} = undef
                        if $schema->{$field}{nullable} && $row{$field} eq '';
                    $row{$field} = LibTmux::Schema->normalize(
                        $schema->{$field}, $row{$field},
                        "$kind.$field",    'Codec'
                    );
                }
                for my $field (@extra) {
                    $row{$field} = undef
                        if $kind eq 'client' && $row{$field} eq '';
                }
                push @out, \%row;
            }
            return \@out;
        }
    );
}

sub _capture_op ($self) {
    my $start = time();
    return $self->_identity_op->then(
        sub ($before) {
            my @kinds = qw(session window pane client);
            LibTmux::Operation->sequence(
                [map { $self->_list_op($_, $before->{version}) } @kinds])
                ->then(
                sub ($lists) {
                    $self->_identity_op->then(
                        sub ($after) {
                            LibTmux::X::AcquisitionRace->throw(message =>
                                    'server generation changed during capture')
                                unless $before->{server_id} eq
                                $after->{server_id}
                                && $before->{generation} eq
                                $after->{generation};
                            my %lists;
                            @lists{@kinds} = @$lists;
                            my (@windows,     @panes,     @links);
                            my (%window_seen, %pane_seen, %link_seen);
                            my $json = JSON::PP->new->canonical;
                            for my $row ($lists{window}->@*) {
                                my %record      = %$row;
                                my $session_id  = delete $record{session_id};
                                my $index       = delete $record{window_index};
                                my $active      = delete $record{window_active};
                                my $fingerprint = $json->encode(\%record);
                                if (exists $window_seen{$record{id}}) {
                                    LibTmux::X::AcquisitionRace->throw(
                                        message =>
'window changed between contextual rows'
                                        )
                                        unless $window_seen{$record{id}} eq
                                        $fingerprint;
                                }
                                else {
                                    $window_seen{$record{id}} = $fingerprint;
                                    push @windows, \%record;
                                }
                                my $link_id = "$session_id:$index";
                                LibTmux::X::AcquisitionRace->throw(message =>
                                        'duplicate session/index association')
                                    if $link_seen{$link_id}++;
                                push @links,
                                    {
                                    id         => $link_id,
                                    session_id => $session_id,
                                    window_id  => $record{id},
                                    index      => 0 + $index,
                                    active     => $active eq '1' ? true : false
                                    };
                            }
                            for my $row ($lists{pane}->@*) {
                                my %record  = %$row;
                                my $context = $row->{session_id} . ':'
                                    . $row->{window_index};
                                LibTmux::X::AcquisitionRace->throw(message =>
'pane context was not captured as a window link'
                                ) unless $link_seen{$context};
                                delete @record{qw(session_id window_index)};
                                my $fingerprint = $json->encode(\%record);
                                if (exists $pane_seen{$record{id}}) {
                                    LibTmux::X::AcquisitionRace->throw(
                                        message =>
'pane changed between contextual rows'
                                        )
                                        unless $pane_seen{$record{id}} eq
                                        $fingerprint;
                                }
                                else {
                                    $pane_seen{$record{id}} = $fingerprint;
                                    push @panes, \%record;
                                }
                            }
                            for my $session ($lists{session}->@*) {
                                my @members =
                                    grep { $_->{session_id} eq $session->{id} }
                                    @links;
                                LibTmux::X::AcquisitionRace->throw(message =>
'captured session has incomplete window links'
                                    )
                                    unless @members
                                    && 1 == grep { $_->{active} } @members;
                            }
                            for my $window (@windows) {
                                my @members =
                                    grep { $_->{window_id} eq $window->{id} }
                                    @panes;
                                LibTmux::X::AcquisitionRace->throw(message =>
                                        'captured window has incomplete panes')
                                    unless @members
                                    && 1 == grep { $_->{active} } @members;
                            }
                            return LibTmux::Snapshot->from_records(
                                server_id    => $before->{server_id},
                                generation   => $before->{generation},
                                complete     => true,
                                sessions     => $lists{session},
                                windows      => \@windows,
                                window_links => \@links,
                                panes        => \@panes,
                                clients      => $lists{client},
                                metadata     => {
                                    capture_start => $start,
                                    capture_end   => time(),
                                    version       => $before->{version},
                                    pid           => $before->{pid}
                                }
                            );
                        }
                    );
                }
                );
        }
    );
}
sub _literal_format ($value) { $value =~ s/#/##/g; $value }

sub _target_op ($self, $kind, $target) {
    my $handle =
        blessed($target) && $target->isa('LibTmux::Entity') ? $target : undef;
    LibTmux::X::InvalidArgument->throw(message => "expected $kind handle")
        if $handle && $handle->kind ne $kind;
    my $id = $handle ? $handle->id : $target;
    LibTmux::X::InvalidArgument->throw(message => "invalid $kind target")
        unless defined($id) && !ref($id) && length($id) && $id !~ /\0/;
    my %pattern = (
        session     => qr/\A\$[0-9]+\z/,
        window      => qr/\A\@[0-9]+\z/,
        pane        => qr/\A%[0-9]+\z/,
        window_link => qr/\A\$[0-9]+:[0-9]+\z/
    );
    LibTmux::X::InvalidArgument->throw(message => "invalid $kind target")
        if $pattern{$kind} && $id !~ $pattern{$kind};
    return $self->_identity_op->then(
        sub ($identity) {
            if ($handle) {
                LibTmux::X::StaleReference->throw(
                    message => 'handle belongs to another server generation')
                    unless $handle->server_id eq $identity->{server_id}
                    && $handle->generation eq $identity->{generation};
                if ($kind eq 'window_link' || $kind eq 'client') {
                    my ($flag, $token, $expected) =
                        $kind eq 'window_link'
                        ? ('-t', 'window_id', $handle->window->id)
                        : ('-c', 'client_pid', $handle->pid);
                    return $self->_cmd_op(
                        ['display-message', '-p', $flag, $id, "#{$token}"])
                        ->then(
                        sub ($result) {
                            my $actual = $result->stdout;
                            $actual =~ s/\n\z//;
                            LibTmux::X::StaleReference->throw(
                                message => 'contextual target was replaced')
                                unless $actual eq $expected;
                            return [$id, $identity];
                        }
                        )->catch(
                        sub ($error) {
                            die $error
                                if blessed($error)
                                && $error->isa('LibTmux::X::StaleReference');
                            LibTmux::X::StaleReference->throw(
                                message => 'contextual target no longer exists',
                                cause   => $error
                            );
                        }
                        );
                }
            }
            return [$id, $identity];
        }
    );
}

sub _pane_command ($args) {
    _check_command($args);
    if (exists $args->{shell_command}) {
        LibTmux::X::InvalidArgument->throw(
            message => 'shell_command must be a NUL-free string')
            if !defined($args->{shell_command})
            || ref($args->{shell_command})
            || $args->{shell_command} =~ /\0/;
        return ($args->{shell_command});
    }
    return () unless exists $args->{command};
    my $argv = $args->{command};
    return ($^X, '-e', 'exec {$ARGV[0]} @ARGV or exit 127', '--', $argv->[0])
        if @$argv == 1;
    return @$argv;
}

sub _creation_format ($kind) {
    LibTmux::Codec->format(qw(socket_path pid start_time version),
        $kind . '_id');
}

sub _created_op ($self, $argv, $kind) {
    return $self->_cmd_op($argv)->then(
        sub ($result) {
            my $receipt;
            my $capture;
            try {
                my $rows = LibTmux::Codec->decode($result->stdout, 5);
                LibTmux::X::Codec->throw(
                    message => 'expected one creation receipt')
                    unless @$rows == 1;
                my ($server_id, $pid, $started, $version, $id) = $rows->[0]->@*;
                LibTmux::X::Codec->throw(
                    message => 'invalid creation generation')
                    unless length($server_id)
                    && $pid     =~ /\A[1-9][0-9]*\z/
                    && $started =~ /\A[0-9]+\z/;
                my %plural = (
                    session => 'sessions',
                    window  => 'windows',
                    pane    => 'panes'
                );
                my $store = LibTmux::Snapshot->from_records(
                    server_id      => $server_id,
                    generation     => "$pid/$started",
                    complete       => false,
                    $plural{$kind} => [{id => $id}]
                );
                $receipt =
                      $kind eq 'session' ? $store->session_by_id($id)
                    : $kind eq 'window'  ? $store->window_by_id($id)
                    :                      $store->pane_by_id($id);
                $capture = $self->_capture_op;
            }
            catch ($error) {
                LibTmux::X::Creation->throw(
                    message =>
                        'creation accepted but receipt/acquisition failed',
                    created    => $receipt,
                    cause      => $error,
                    result     => $result,
                    dispatched => true
                );
            }
            return $capture->then(
                sub ($snapshot) {
                    LibTmux::X::AcquisitionRace->throw(
                        message => 'server changed after creation')
                        unless $snapshot->server_id eq $receipt->server_id
                        && $snapshot->generation eq $receipt->generation;
                    my $id = $receipt->id;
                    my $entity =
                          $kind eq 'session' ? $snapshot->session_by_id($id)
                        : $kind eq 'window'  ? $snapshot->window_by_id($id)
                        :                      $snapshot->pane_by_id($id);
                    LibTmux::X::AcquisitionRace->throw(message =>
                            'created entity disappeared before acquisition')
                        unless $entity;
                    return $entity;
                }
            )->catch(
                sub ($error) {
                    LibTmux::X::Creation->throw(
                        message => 'creation accepted but acquisition failed',
                        created => $receipt,
                        cause   => $error,
                        result  => $result,
                        dispatched => true
                    );
                }
            );
        }
    );
}

# Refuse from the registry that capabilities.json is generated from.
sub _supported ($self, $version, @keys) {
    for my $entry (LibTmux::Schema->catalog->{capabilities}->@{@keys}) {
        LibTmux::X::Unsupported->throw(message =>
"$entry->{id} needs tmux $entry->{since} or newer; found $version"
        ) unless $self->at_least($version, $entry->{since});
    }
    return;
}

# One read names the daemon's release and generation, the pane and the process
# in it, so none can change between a check and the answer that comes with it.
#
# A handle that has found another process in its pane stays lost. From 3.8 what
# that one leaves can look like the end of the program.
sub _program_op ($self, $program, $any_release = false) {
    return LibTmux::Operation->value({respawned => true}) if $program->{lost};
    my $own    = $program->{own};
    my @fields = (
        qw(socket_path pid start_time version pane_id pane_pid pane_tty),
        $own, qw(pane_dead pane_dead_status pane_dead_signal pane_pipe pid)
    );

    # tmux learns how a process ended as it reaps it. So a pane that held one
    # gone before this read reports an end, unless it was respawned since.
    # https://github.com/tmux/tmux/blob/3.8/server.c#L467-L515
    my $gone = LibTmux::Program::_reaped($program->{process});
    return $self->_record_op($program->pane_id, \@fields)->then(
        sub ($row) {
            $self->_supported($row->{version}, 'program_owned')
                unless $any_release;
            LibTmux::X::StaleReference->throw(
                message => 'program belongs to another server generation')
                unless $row->{socket_path} eq $program->server_id
                && "$row->{pid}/$row->{start_time}" eq $program->generation;

            # display-message answers for a target it cannot find.
            LibTmux::X::NoSuchTarget->throw(
                message => 'program pane no longer exists')
                unless $row->{pane_id} eq $program->pane_id;
            $row->{respawned} = $program->{lost} ||=
                _respawned($row, $own, $program->{process}{id});
            return $row
                if $row->{respawned}
                || !$gone
                || length $row->{pane_pid}
                || LibTmux::Program::_exit($row);
            return $self->_local_op($program)->then(
                sub ($local) {
                    $row->{respawned} = $program->{lost} ||= $local;
                    return $row;
                }
            );
        }
    );
}

# tmux keeps the command a pane was last started with. From 3.8 it names no
# process once the program's terminal is closed, so there a respawn with the
# same command does not show.
# https://github.com/tmux/tmux/blob/3.8/format.c#L2580-L2585
#
# From 3.8a a pane emptied with respawn-pane -E has no terminal; a program that
# closed its own leaves the name.
# https://github.com/tmux/tmux/blob/3.8a/spawn.c#L458-L466
sub _respawned ($row, $own, $id) {
    return true unless $row->{$own} && length $row->{pane_tty};
    return length $row->{pane_pid}  && $row->{pane_pid} ne $id;
}

# Whether the daemon runs in our PID namespace. One in another container can
# answer on the same socket, and its process IDs name other processes here.
#
# The job is the condition of an if-shell, and not a run-shell that prints the
# link. From 3.5 to 3.7c tmux ends, with every session, when it prints what a
# run-shell job wrote, or that it failed, to a client that is gone. It prints
# neither for if-shell, and runs no command of a client that is gone.
# https://github.com/tmux/tmux/blob/3.7c/cmd-run-shell.c#L78-L105
# https://github.com/tmux/tmux/blob/3.7c/cmd-if-shell.c#L137-L175
sub _local_op ($self, $program) {
    my $link = '/proc/self/ns/pid';
    my $here = readlink($link) // return LibTmux::Operation->value(false);
    my $yes  = 'libtmux-local';
    my $ask  = $self->_guarded_op(
        sub {
            $self->_identity_op->then(
                sub ($identity) {
                    LibTmux::X::StaleReference->throw(message =>
                            'program belongs to another server generation')
                        unless $identity->{generation} eq $program->generation;
                    $self->_chain_op(
                        _guard(undef, $identity, qw(pid start_time)),
                        [
                            'if-shell',
                            qq(test "\$(readlink $link)" = '$here'),
                            "display-message -p $yes"
                        ]
                    );
                }
            );
        }
    );
    return $self->_reply_op($ask)->then(
        sub ($reply) {
            return !!grep { $_ eq "$yes\n" } split /^/, $reply->{text};
        }
    );
}

sub _own_row ($row) {
    LibTmux::X::StaleReference->throw(
        message => 'program pane was respawned and no longer holds the program',
        respawned => true
    ) if $row->{respawned};
    return $row;
}

# What tells one holder of a pane from the next.
my @HOLDER = qw(pid start_time pane_pid pane_tty);

# tmux has no such command: a call that reaches it fails there, before the
# commands that follow.
my $REFUSAL = 'libtmux-refused';

# The first command of a call whose others may act only on what an earlier
# read saw. The comparison alone would pass when tmux cuts both sides off.
sub _guard ($target, $row, @fields) {
    my $seen = join '/', map { /#/ ? $_ : "#{$_}" } @fields;
    my $held = join '/', $row->@{@fields};
    return [
        'if-shell', '-F',
        (defined $target ? ('-t', $target) : ()),
        "#{?#{==:$seen,$held},#{pid},}",
        '', $REFUSAL
    ];
}

# Run an operation that starts with a guard, and build it again from a fresh
# read when the guard refused it.
sub _guarded_op ($self, $build, $left = $ATTEMPTS) {
    return $build->()->catch(
        sub ($error) {
            die $error
                unless blessed($error)
                && $error->isa('LibTmux::X::Command')
                && $error->message =~ /unknown command: $REFUSAL/;
            return $self->_guarded_op($build, $left - 1) if $left > 1;
            LibTmux::X::Codec->throw(
                message => "tmux refused the commands $ATTEMPTS times");
        }
    );
}

# Act on the program's pane only while the program holds it.
sub _held_op ($self, $program, $commands, $any_release = false) {
    return $self->_guarded_op(
        sub {
            $self->_program_op($program, $any_release)->then(\&_own_row)->then(
                sub ($row) {
                    $self->_chain_op(
                        _guard(
                            $program->pane_id, $row,
                            @HOLDER,           $program->{own}
                        ),
                        $commands->()
                    );
                }
            );
        }
    );
}

sub _screen_op ($self, $program, $lines, $bytes, $left = $ATTEMPTS) {
    my $pane = $program->pane_id;

    # tmux reads the count as an int and, given one it cannot read, captures
    # the visible screen alone.
    my $from   = $lines < 2**31 ? $lines : 2**31 - 1;
    my @fields = (
        qw(history_size history_added history_collected),
        @LibTmux::Program::BEGAN,
        qw(alternate_on pane_dead pane_dead_status pane_dead_signal pid)
    );

    # The program's rows end where the record starts. It can print rows that
    # look like one, but not with a mark made for this call.
    my $mark    = _mark();
    my $capture = sub {
        ['capture-pane', '-p', '-J', '-t', $pane, '-S', -$from],
            ['display-message', '-p', '-t', $pane,
            "$mark\t" . _format(@fields)];
    };
    return $self->_reply_op($self->_held_op($program, $capture))->then(
        sub ($reply) {
            if ($reply->{text} =~ /\A(.*^|)\Q$mark\E\t([^\n]*\n)/ms) {
                my ($screen, $record) = ($1, $2);
                my $row = _whole($record, @fields);
                return LibTmux::Program::_screen($screen, $row, $lines, $bytes,
                    $program->{began})
                    if $row;
            }
            return $self->_screen_op($program, $lines, $bytes, $left - 1)
                if _again($reply, $left);
            LibTmux::X::Codec->throw(
                message => "tmux gave no whole record in $ATTEMPTS replies: "
                    . join(' ', @fields));
        }
    );
}

# tmux executes two or more arguments itself. It hands a single argument to a
# shell, and writes its own PATH, PWD, SHELL and TMUX_PANE over the values -e
# gives, so env starts those. env takes the environment as arguments: none of
# it can change how env itself runs.
# https://github.com/tmux/tmux/blob/3.7/spawn.c#L322-L348
# https://github.com/tmux/tmux/blob/3.7/spawn.c#L427-L431
# https://github.com/tmux/tmux/blob/3.7/spawn.c#L459-L487
sub _program_command ($argv, $environment) {
    my @pairs = map { "$_=$environment->{$_}" } sort keys %$environment;
    return ((map { ('-e', $_) } @pairs), '--', @$argv)
        if @$argv > 1
        && !grep { exists $environment->{$_} } qw(PATH PWD SHELL TMUX_PANE);
    LibTmux::X::InvalidArgument->throw(
        message => 'env cannot start a program whose name is - or holds =')
        if $argv->[0] =~ /=|\A-\z/;
    return ('--', '/usr/bin/env', '--', @pairs, @$argv);
}

my @PLACED = qw(socket_path pid start_time version
    session_id window_id pane_id pane_pid pane_start_command pid);

# The handle on the placeholder that was started with this mark, if a row of the
# text is about it. A hook of the user's can print one about another pane.
sub _marked ($text, $mark) {
    for my $line (split /^/, $text) {
        my $row = _whole($line, @PLACED);
        return _placeholder($row, $mark)
            if $row && $row->{pane_start_command} =~ / \Q$mark\E\z/;
    }
    return undef;
}

# Find the pane whose placeholder was started with this mark.
sub _marked_op ($self, $mark, $left = $ATTEMPTS) {
    return $self->_reply_op(
        $self->_cmd_op(
            ['list-panes', '-a', '-F', LibTmux::Codec->format(@PLACED)],
            $self->_leave_opts
        )
    )->then(
        sub ($reply) {
            my $holder = _marked($reply->{text}, $mark);
            return $holder if $holder;
            my $cut = grep { !_whole($_, @PLACED) } split /^/, $reply->{text};
            return $self->_marked_op($mark, $left - 1) if $cut && $left > 1;
            LibTmux::X::Codec->throw(
                message =>
                    'tmux did not say which pane it created for the program'
                    . (
                    $cut ? "; one whose command ends in $mark can be left" : ''
                    )
            );
        }
    );
}

# A word that nothing else in tmux bears.
sub _mark () { return join '-', 'libtmux', $$, int(time), int rand 2**32 }

# Create a pane around a placeholder, a shell that waits, and return a handle
# on that.
sub _place_op ($self, $args, $stop) {
    my $mark   = _mark();
    my @create = ('-d', '-P', '-F', LibTmux::Codec->format(@PLACED));
    my @wait   = ('--', '/bin/sh', '-c', 'read -r line', $mark);
    my @size =
        map { exists $args->{$_->[1]} ? ($_->[0], $args->{$_->[1]}) : () }
        (['-x', 'width'], ['-y', 'height']);
    my $create = $self->_guarded_op(
        sub {
            return $self->_target_op('session', $args->{session})->then(
                sub ($target) {
                    my ($id, $identity) = @$target;
                    $self->_supported($identity->{version}, 'program_owned');
                    $stop->();
                    return $self->_chain_op(
                        _guard("$id:", $identity, qw(pid start_time)),
                        ['new-window', @create, '-t', "$id:", @wait]
                    );
                }
            ) if exists $args->{session};
            return $self->_identity_op->catch(
                sub ($error) {
                    die $error
                        unless blessed($error)
                        && $error->isa('LibTmux::X::NoServer');
                    return undef;
                }
            )->then(
                sub ($identity) {

                    # Where no daemon answers the checked executable will
                    # become it.
                    $self->_supported(
                          $identity
                        ? $identity->{version}
                        : $self->{binary_version},
                        'program_owned'
                    );
                    $stop->();
                    return $self->_chain_op(
                        (
                            $identity
                            ? _guard(undef, $identity, qw(pid start_time))
                            : ()
                        ),
                        ['new-session', @create, @size, @wait]
                    );
                }
            );
        }
    );
    return $self->_reply_op($create)->then(
        sub ($reply) {
            return _marked($reply->{text}, $mark)
                // $self->_marked_op($mark)
                ->catch(sub ($error) { die $reply->{error} // $error });
        }
    )->catch(
        sub ($error) {

            # tmux can have created the pane without an answer to this call.
            die $error
                unless blessed($error)
                && $error->dispatched
                && grep { $error->isa("LibTmux::X::$_") }
                qw(Timeout OutputLimit Transport);
            my $fail = sub { die $error };
            return $self->_marked_op($mark)
                ->then(sub ($holder) { $self->_undo_op($holder, $error) })
                ->catch($fail);
        }
    );
}

# The option that keeps what tmux started in the pane: the process ID and the
# command. The full stop shows that tmux had time for all of it.
my $RECEIPT = '@libtmux_program';
my $STARTED = '#{pane_pid} #{pane_start_command} .';

sub _placeholder ($row, $mark) {
    return LibTmux::Program->_new(
        server_id  => $row->{socket_path},
        generation => "$row->{pid}/$row->{start_time}",
        daemon     => $row->{pid},
        own        => "#{m:* $mark,#{pane_start_command}}",
        process    => LibTmux::Program::_recorded($row->@{qw(pane_pid pid)}),
        map { $_ => $row->{$_} } qw(session_id window_id pane_id)
    );
}

# The handle on the program that took the place of the placeholder, or undef
# when tmux has not recorded one.
sub _became ($holder, $row) {
    my ($id) = $row->{$RECEIPT} =~ /\A([1-9][0-9]*) .* \.\z/s or return undef;
    my $process = LibTmux::Program::_recorded($id, $holder->{daemon});

    # /proc showed the placeholder, so a program it does not show has ended.
    $process->{started} //= '' if defined $holder->{process}{started};
    return LibTmux::Program->_new(
        %$holder,
        process => $process,
        began   => {$row->%{@LibTmux::Program::BEGAN}},
        own     => "#{==:#{$RECEIPT},$id #{pane_start_command} .}"
    );
}

# Remove the pane a failed start created, on any release, and report why the
# start failed. Somebody else's process in it stays, and so does a pane of
# another daemon that answers now.
sub _undo_op ($self, $holder, $error) {
    my $fail = sub { die $error };
    my $pane = $holder->pane_id;
    return $self->_record_op($pane, [$RECEIPT, 'pid'])->then(
        sub ($row) {
            $self->_held_op(_became($holder, $row) // $holder,
                sub { ['kill-pane', '-t', $pane] }, true);
        }
    )->then($fail)->catch($fail);
}

sub _check_command ($args) {
    LibTmux::X::InvalidArgument->throw(
        message => 'command and shell_command are exclusive')
        if exists($args->{command}) && exists($args->{shell_command});
    return unless exists $args->{command};
    my $argv = $args->{command};
    LibTmux::X::InvalidArgument->throw(
        message => 'command must be a nonempty literal argument array')
        unless ref($argv) eq 'ARRAY' && @$argv;
    for (@$argv) {
        LibTmux::X::InvalidArgument->throw(
            message => 'command arguments must be NUL-free scalars')
            if !defined($_) || ref($_) || /\0/;
    }
    return;
}

sub _start_program_op ($self, %args) {
    _check_command(\%args);
    my @command = _program_command($args{command}, $args{environment} // {});
    LibTmux::X::InvalidArgument->throw(
        message => 'width and height need a new session; omit session')
        if exists($args{session})
        && (exists($args{width}) || exists($args{height}));
    unshift @command, ('-c', _literal_format($args{cwd})) if exists $args{cwd};
    my $gone = $args{-gone} // sub { false };

    # Thrown inside the start, so the pane it created is removed as after
    # any other failure.
    my $stop = sub {
        LibTmux::X::Cancelled->throw(message => 'program start was cancelled')
            if $gone->();
    };
    return $self->_place_op(\%args, $stop)->then(
        sub ($holder) {
            my $pane = $holder->pane_id;

            # The placeholder does not exit, so retention is on before the
            # program runs and a program that exits at once is still kept.
            my %retain =
                ('remain-on-exit' => 'on', 'remain-on-exit-format' => '');
            my @run =
                map { ['set-option', '-p', '-t', $pane, '--', $_, $retain{$_}] }
                sort keys %retain;

            # A respawn clears the screen and keeps the history, where what
            # the placeholder printed can have scrolled.
            push @run, ['clear-history', '-t', $pane];
            push @run, ['respawn-pane', '-k', '-t', $pane, @command];

            # One command records both the process and its command: a hook of
            # the user's can make tmux wait after any, and meanwhile the
            # program can end, which hides its ID from 3.8, or the pane can be
            # respawned. Where the record was cut off it is made again.
            push @run,
                ['set-option', '-p', '-F', '-t', $pane, $RECEIPT, $STARTED];
            push @run,
                (
                [
                    'if-shell',
                    '-F',
                    '-t',
                    $pane,
                    "#{?#{m:* .,#{$RECEIPT}},,#{pid}}",
                    "set-option -p -F -t '$pane' $RECEIPT '$STARTED'"
                ]
                ) x 2;
            my @fields = ($RECEIPT, @LibTmux::Program::BEGAN, 'pid');
            push @run, ['display-message', '-p', '-t', $pane, _format(@fields)];
            return $self->_reply_op(
                $self->_held_op($holder, sub { $stop->(); @run }))->then(
                sub ($reply) {
                    my $row = _first_whole($reply->{text}, @fields);
                    die $reply->{error}
                        if $reply->{error} && !length $reply->{text};
                    return $row // $self->_record_op($pane, \@fields);
                }
                )->then(
                sub ($row) {
                    my $program = _became($holder, $row);
                    LibTmux::X::Codec->throw(message =>
                            'tmux gave no process ID for the program it started'
                    ) unless $program;
                    $stop->();
                    return $program;
                }
                )->catch(sub ($error) { $self->_undo_op($holder, $error) });
        }
    );
}

sub _prepare ($self, $name, %args) {
    if ($name eq 'select_layout') {
        my $layout  = $args{layout};
        my @matches = grep { index($_, $layout) == 0 }
            qw(even-horizontal even-vertical main-horizontal main-vertical tiled);
        LibTmux::X::InvalidArgument->throw(message =>
'layout must be an unambiguous predefined name or a checksum-prefixed tmux layout'
        ) unless @matches == 1 || $layout =~ /\A[0-9a-fA-F]{4},/;
    }
    if ($name eq 'snapshot') { return $self->_capture_op }
    if ($name eq 'execute') {
        return $self->_raw_op(delete($args{argv}), %args);
    }
    if ($name eq 'cmd') { return $self->_cmd_op($args{argv}) }
    if ($name eq 'clients') {
        return $self->_capture_op->then(sub ($s) { $s->clients });
    }
    if ($name eq 'listings') {
        return $self->_identity_op->then(
            sub ($identity) {
                $self->_list_op($args{kind}, $identity->{version});
            }
        );
    }
    if ($name eq 'new_session') {
        LibTmux::X::InvalidArgument->throw(
            message => 'session name is required')
            unless defined($args{name}) && !ref($args{name});
        my @argv = (
            'new-session', '-d', '-P', '-F', _creation_format('session'),
            '-s',          _literal_format($args{name})
        );
        push @argv, ('-x', $args{width})                if exists $args{width};
        push @argv, ('-y', $args{height})               if exists $args{height};
        push @argv, ('-c', _literal_format($args{cwd})) if exists $args{cwd};
        push @argv, map { ('-e', $_ . '=' . $args{environment}{$_}) }
            sort keys %{$args{environment} // {}};
        push @argv, '--', _pane_command(\%args);
        return $self->_identity_op->catch(
            sub ($error) {
                die $error
                    unless blessed($error)
                    && $error->isa('LibTmux::X::NoServer');
                undef;
            }
        )->then(sub { $self->_created_op(\@argv, 'session') });
    }
    if ($name eq 'new_window' || $name eq 'split_pane') {
        my $split   = $name eq 'split_pane';
        my @command = _pane_command(\%args);
        return $self->_target_op($split ? 'pane' : 'session',
            $args{$split ? 'pane' : 'session'})->then(
            sub ($target) {
                my @argv = (
                    $split ? 'split-window' : 'new-window',
                    '-d',
                    '-P',
                    '-F',
                    $split
                    ? _creation_format('pane')
                    : _creation_format('window'),
                    '-t',
                    $split ? $target->[0] : $target->[0] . ':'
                );
                push @argv, '-h' if $split && $args{horizontal};
                if (!$split && exists $args{name}) {
                    push @argv, ('-n', _literal_format($args{name}));
                }
                push @argv, ('-c', _literal_format($args{cwd}))
                    if exists $args{cwd};
                push @argv, map { ('-e', $_ . '=' . $args{environment}{$_}) }
                    sort keys %{$args{environment} // {}};
                push @argv, '--', @command;
                return $self->_created_op(\@argv, $split ? 'pane' : 'window');
            }
            );
    }
    if ($name eq 'link_window') {
        return $self->_target_op('window', $args{window})->then(
            sub ($window) {
                $self->_target_op('session', $args{session})->then(
                    sub ($session) {
                        $self->_cmd_op(
                            [
                                'link-window', '-s', $window->[0], '-t',
                                $session->[0] . ':' . ($args{index} // '')
                            ]
                        )->then(sub { undef });
                    }
                );
            }
        );
    }
    if ($name eq 'move_window') {
        return $self->_target_op('window_link', $args{link})->then(
            sub ($link) {
                $self->_target_op('session', $args{session})->then(
                    sub ($session) {
                        $self->_cmd_op(
                            [
                                'move-window', '-s', $link->[0], '-t',
                                $session->[0] . ':' . ($args{index} // '')
                            ]
                        )->then(sub { undef });
                    }
                );
            }
        );
    }
    my %simple = (
        rename_session =>
            ['session', 'session', 'rename-session', 'name', 'format'],
        rename_window =>
            ['window', 'window', 'rename-window', 'name', 'format'],
        unlink_window => ['window_link', 'link',    'unlink-window'],
        select_window => ['window_link', 'link',    'select-window'],
        select_pane   => ['pane',        'pane',    'select-pane'],
        select_layout => ['window',      'window',  'select-layout', 'layout'],
        kill_pane     => ['pane',        'pane',    'kill-pane'],
        kill_window   => ['window',      'window',  'kill-window'],
        kill_session  => ['session',     'session', 'kill-session'],
        detach_client => ['client',      'client',  'detach-client'],
    );
    if (my $spec = $simple{$name}) {
        return $self->_target_op($spec->[0], $args{$spec->[1]})->then(
            sub ($target) {
                my @argv = ($spec->[2], '-t', $target->[0]);
                if ($spec->[3]) {
                    LibTmux::X::InvalidArgument->throw(
                        message => "$spec->[3] is required")
                        unless defined $args{$spec->[3]};
                    push @argv, '--',
                        $spec->[4]
                        ? _literal_format($args{$spec->[3]})
                        : $args{$spec->[3]};
                }
                return $self->_cmd_op(\@argv)->then(sub { undef });
            }
        );
    }
    if ($name eq 'kill_server') {
        return $self->_cmd_op(['kill-server'])->then(sub { undef });
    }
    if (   $name eq 'resize_pane'
        || $name eq 'set_title'
        || $name eq 'send_keys'
        || $name eq 'send_text'
        || $name eq 'capture_pane')
    {
        return $self->_target_op('pane', $args{pane})->then(
            sub ($target) {
                my @argv;
                if ($name eq 'resize_pane') {
                    @argv = ('resize-pane', '-t', $target->[0]);
                    push @argv, ('-x', $args{width})  if exists $args{width};
                    push @argv, ('-y', $args{height}) if exists $args{height};
                }
                elsif ($name eq 'set_title') {
                    @argv = (
                        'select-pane', '-t', $target->[0], '-T',
                        _literal_format($args{title})
                    );
                }
                elsif ($name eq 'send_keys') {
                    LibTmux::X::InvalidArgument->throw(
                        message => 'keys must be an array reference')
                        unless ref($args{keys}) eq 'ARRAY';
                    @argv = (
                        'send-keys', '-t', $target->[0], '--',
                        $args{keys}->@*
                    );
                }
                elsif ($name eq 'send_text') {
                    @argv = (
                        'send-keys', '-t', $target->[0], '-l', '--', $args{text}
                    );
                }
                else {
                    @argv = ('capture-pane', '-p', '-t', $target->[0]);
                    push @argv, ('-S', $args{start}) if exists $args{start};
                    push @argv, ('-E', $args{end})   if exists $args{end};
                }
                return $self->_cmd_op(\@argv)->then(
                    sub ($result) {
                        return $result->stdout if $name eq 'capture_pane';
                        return $self->_cmd_op(
                            ['send-keys', '-t', $target->[0], 'Enter'])
                            ->then(sub { undef })
                            if $name eq 'send_text' && $args{enter};
                        return undef;
                    }
                );
            }
        );
    }
    if (   $name eq 'set_option'
        || $name eq 'get_option'
        || $name eq 'unset_option')
    {
        my %scope =
            (session => '', window => '-w', pane => '-p', server => '-s');
        my $scope = $args{scope} // 'session';
        LibTmux::X::InvalidArgument->throw(message => 'unknown option scope')
            unless exists $scope{$scope};
        my @argv = ($name eq 'get_option' ? 'show-options' : 'set-option');
        push @argv, $scope{$scope} if length $scope{$scope};
        push @argv, '-g'           if $args{global};
        push @argv, ('-t', $args{target}) if exists $args{target};
        push @argv, '-A' if $name eq 'get_option' && $args{inherited};
        push @argv, '-u' if $name eq 'unset_option';
        push @argv, '--', $args{name};
        push @argv, $args{value} if $name eq 'set_option';
        return $self->_cmd_op(\@argv)->then(
            sub ($result) {
                return undef unless $name eq 'get_option';
                return LibTmux::Codec->_option_value($result->stdout,
                    $args{name});
            }
        );
    }
    if ($name eq 'set_hook' || $name eq 'show_hooks') {
        my @argv = ($name eq 'set_hook' ? 'set-hook' : 'show-hooks');
        push @argv, '-g' if $args{global};
        push @argv, ('-t', $args{target}) if exists $args{target};
        push @argv, ('--', $args{name}, $args{command}) if $name eq 'set_hook';
        return $self->_cmd_op(\@argv)
            ->then(sub ($r) { $name eq 'show_hooks' ? $r->stdout : undef });
    }
    if ($name =~ /\A(?:set|get|unset)_environment\z/) {
        LibTmux::X::InvalidArgument->throw(
            message => 'invalid environment name')
            unless defined($args{name})
            && $args{name} =~ /\A[A-Za-z_][A-Za-z_0-9]*\z/;
        my $target =
            exists($args{session})
            ? $self->_target_op('session', $args{session})
            : LibTmux::Operation->value(undef);
        return $target->then(
            sub ($resolved) {
                my @argv = (
                    $name eq 'get_environment'
                    ? 'show-environment'
                    : 'set-environment'
                );
                push @argv, defined($resolved) ? ('-t', $resolved->[0]) : '-g';
                push @argv, '-s' if $name eq 'get_environment';
                push @argv, '-u' if $name eq 'unset_environment';
                push @argv, '--', $args{name};
                push @argv, $args{value} if $name eq 'set_environment';
                return $self->_cmd_op(\@argv)->then(
                    sub ($r) {
                        return undef unless $name eq 'get_environment';
                        my $text =
                            LibTmux::Codec->_environment_value($r->stdout,
                            $args{name});
                        LibTmux::X::Command->throw(
                            message => 'environment variable is unset',
                            result  => $r
                        ) unless defined $text;
                        return $text;
                    }
                );
            }
        );
    }
    if (   $name eq 'set_buffer'
        || $name eq 'show_buffer'
        || $name eq 'delete_buffer')
    {
        my @argv = (
              $name eq 'set_buffer'  ? 'load-buffer'
            : $name eq 'show_buffer' ? 'show-buffer'
            : 'delete-buffer',
            '-b', $args{name}
        );
        push @argv, '-' if $name eq 'set_buffer';
        return $self->_cmd_op(\@argv,
            $name eq 'set_buffer' ? (stdin => $args{data}) : ())->then(
            sub ($r) {
                $name eq 'show_buffer' ? $r->stdout : undef;
            }
            );
    }
    if ($name eq 'start_program') { return $self->_start_program_op(%args) }
    if ($name eq 'poll_program') {
        return $self->_program_op($args{program})->then(\&_own_row)->then(
            sub ($row) {

                # Tells a wait whether output can still come.
                $args{-row}->$* = $row if $args{-row};
                return LibTmux::Program::_exit($row);
            }
        );
    }
    if ($name eq 'capture_program') {
        return $self->_screen_op(
            $args{program},
            $args{lines}     // 2000,
            $args{max_bytes} // 1024 * 1024
        );
    }
    if ($name eq 'terminate_program') {
        my ($signal, $known) =
            LibTmux::Program::_signal($args{signal} // 'TERM');
        LibTmux::X::InvalidArgument->throw(
            message => 'signal must be a signal name such as TERM')
            unless $signal && defined $known;
        my $program      = $args{program};
        my $already_lost = $program->{lost};
        my $process      = $program->{process};
        my $foreign      = sub ($row) {
            _own_row($row);
            LibTmux::X::Transport->throw(message =>
                    '/proc does not show the processes of this tmux server');
        };
        return $self->_program_op($program)->then(
            sub ($row) {
                _own_row($row) if $already_lost;
                my $gone = sub { _own_row($row); return false };
                return false
                    if !$row->{respawned} && LibTmux::Program::_exit($row);
                $foreign->($row) unless defined $process->{started};
                return $self->_local_op($program)->then(
                    sub ($local) {
                        $foreign->($row) unless $local;
                        return $gone->()
                            unless LibTmux::Program::_running($process);
                        return true if kill $signal, $process->{id};
                        return $gone->() if $!{ESRCH};
                        LibTmux::X::Transport->throw(message =>
"signal $known to process $process->{id} failed: $!"
                        );
                    }
                );
            }
        );
    }
    if ($name eq 'close_program') {
        my $program = $args{program};
        my $sent    = false;
        my $remove  = sub {
            $sent = true;
            return ['kill-pane', '-t', $program->pane_id];
        };
        return $self->_held_op($program, $remove)->then(sub { undef })->catch(
            sub ($error) {
                die $error
                    unless $sent
                    && blessed($error)
                    && grep { $error->isa("LibTmux::X::$_") }
                    qw(Command Timeout OutputLimit Transport);

                # A hook that runs after the removal can fail the call, or keep
                # it from ending in time.
                return $self->_program_op($program)->then(sub { die $error });
            }
        )->catch(
            sub ($error) {

                # The pane cannot outlive its daemon generation. One that
                # somebody else respawned is still there.
                die $error
                    unless blessed($error)
                    && !$error->{respawned}
                    && grep { $error->isa("LibTmux::X::$_") }
                    qw(NoSuchTarget NoServer StaleReference);
                undef;
            }
        );
    }
    if ($name eq 'batch') {
        LibTmux::X::InvalidArgument->throw(
            message => 'batch needs an array of argv arrays')
            unless ref($args{requests}) eq 'ARRAY';
        my @ops = map {
            $self->_raw_op($_)
                ->then(sub ($r) { +{result => $r, error => undef} })
                ->catch(sub ($e) { +{result => undef, error => $e} })
        } $args{requests}->@*;
        return LibTmux::Operation->sequence(\@ops);
    }
    if ($name eq 'query_panes') {
        require LibTmux::QueryPlan;
        my $observer = delete $args{on_verification};
        my $plan     = LibTmux::QueryPlan->new(%args);
        my $finish   = sub ($selection, $report) {
            $observer->($report) if defined $observer;
            return $selection;
        };
        return $self->_capture_op->then(
            sub ($snapshot) {
                my $local = $snapshot->panes->where($plan->filter);
                return $finish->(
                    $local, $plan->_verification_report($snapshot, $local, {})
                ) if $plan->policy eq 'never';
                my $lowered = $plan->lowering($snapshot->metadata->{version});
                LibTmux::X::Unsupported->throw(message =>
                        'query has no complete exact native implementation')
                    if $plan->policy eq 'require' && !$lowered->{exact};
                return $finish->(
                    $local,
                    $plan->_verification_report($snapshot, $local, $lowered)
                ) unless defined $lowered->{filter};
                return $self->_cmd_op(
                    [
                        'list-panes', '-a',
                        '-f',         $lowered->{filter},
                        '-F',         '#{pane_id}'
                    ]
                )->then(
                    sub ($r) {
                        my (%native, @native);
                        for my $id (grep { length } split /\n/, $r->stdout) {
                            LibTmux::X::Codec->throw(
                                message => 'invalid native candidate ID')
                                unless $id =~ /\A%[0-9]+\z/;
                            push @native, $id unless $native{$id}++;
                        }
                        my $report =
                            $plan->_verification_report($snapshot, $local,
                            $lowered, \@native);
                        if (
                            $report->{status} eq 'disagreed'
                            && ($plan->_is_native || $plan->policy eq 'require')
                            )
                        {
                            LibTmux::X::QueryMismatch->throw(
                                message =>
'native candidates disagree with captured data; cause undetermined',
                                verification => $report
                            );
                        }
                        my $selection =
                            $plan->_is_native
                            ? $snapshot->panes->grep(
                            sub ($pane) { $native{$pane->id} })
                            : $local;
                        return $finish->($selection, $report);
                    }
                );
            }
        );
    }
    LibTmux::X::InvalidArgument->throw(message => "unknown operation $name");
}

sub operation ($self, $name, %args) { $self->_operation($name, \%args) }

# The async facade adds what no caller may pass: a probe that tells a program
# start its caller has given up.
sub _operation ($self, $name, $given, %private) {
    my %args = %$given;
    $self->_validate_options($name, \%args);
    for my $key (qw(argv keys command)) {
        $args{$key} = [$args{$key}->@*] if ref($args{$key}) eq 'ARRAY';
    }
    $args{environment} = {%{$args{environment}}} if exists $args{environment};
    $args{requests} =
        [map { ref($_) eq 'ARRAY' ? [@$_] : $_ } $args{requests}->@*]
        if exists $args{requests};
    if ($name eq 'explain_panes') {
        require LibTmux::QueryPlan;
        return LibTmux::Operation->value(LibTmux::QueryPlan->new(%args));
    }
    %args = (%args, %private);
    my $operation = $self->_prepare($name, %args);
    return $self->_binary_op->then(sub { $operation });
}

sub _validate_options ($self, $name, $args) {
    my $spec = LibTmux::Schema->catalog->{operations}{$name};
    LibTmux::X::InvalidArgument->throw(message => "unknown operation $name")
        unless $spec;
    my $params = $spec->{parameters};
    LibTmux::X::InvalidArgument->throw(message => "unknown $name option $_")
        for sort grep { !exists $params->{$_} } keys %$args;
    for my $key (sort keys %$params) {
        my $param = $params->{$key};
        LibTmux::X::InvalidArgument->throw(message => "$name requires $key")
            if $param->{required} && !exists $args->{$key};
        next unless exists $args->{$key};
        my $value = $args->{$key};
        my $type  = $param->{type};
        my $valid = true;
        if ($type eq 'text' || $type eq 'bytes') {
            $valid =
                   defined($value)
                && !ref($value)
                && ($type eq 'bytes' ? !utf8::is_utf8($value) : $value !~ /\0/);
        }
        elsif ($type eq 'integer'
            || $type eq 'positive'
            || $type eq 'nonnegative')
        {
            $valid =
                   defined($value)
                && !ref($value)
                && "$value" =~ /\A-?[0-9]+\z/
                && length("$value") < 16;
            $valid &&= $value > 0  if $type eq 'positive';
            $valid &&= $value >= 0 if $type eq 'nonnegative';
        }
        elsif ($type eq 'boolean') {
            $valid =
                   defined($value)
                && !ref($value)
                && (JSON::PP::is_bool($value)
                || "$value" eq '0'
                || "$value" eq '1');
        }
        elsif ($type eq 'target') {
            $valid = defined($value)
                && (!ref($value)
                || blessed($value) && $value->isa('LibTmux::Entity'));
        }
        elsif ($type eq 'argv' || $type eq 'keys' || $type eq 'requests') {
            $valid = ref($value) eq 'ARRAY';
            if ($valid && $type ne 'requests') {
                $valid = !grep { !defined($_) || ref($_) || /\0/ } @$value;
            }
            $valid &&= @$value > 0 if $type eq 'argv';
        }
        elsif ($type eq 'seconds') {
            $valid =
                   defined($value)
                && !ref($value)
                && "$value" =~ /\A(?:[0-9]+(?:\.[0-9]+)?|\.[0-9]+)\z/
                && $value > 0
                && $value <= 86400;
        }
        elsif ($type eq 'callback') { $valid = ref($value) eq 'CODE' }
        elsif ($type eq 'program') {
            $valid = blessed($value) && $value->isa('LibTmux::Program');
        }
        elsif ($type eq 'handle') { $valid = defined(fileno($value)) }
        elsif ($type eq 'environment') {
            $valid = ref($value) eq 'HASH';
            if ($valid) {
                $valid = !grep {
                           $_ !~ /\A[A-Za-z_][A-Za-z_0-9]*\z/
                        || !defined($value->{$_})
                        || ref($value->{$_})
                        || $value->{$_} =~ /\0/
                } keys %$value;
            }
        }
        LibTmux::X::InvalidArgument->throw(
            message => "invalid $name.$key; expected $type")
            unless $valid;
    }
}

sub _run ($self, $operation, $shielded = false) {
    my ($value, $error, $finished);
    $operation->run(
        sub ($request, $done, $fail) {
            $request->{shielded} = true if $shielded;
            try { $done->(LibTmux::Transport->run(%$request)) }
            catch ($caught) { $fail->($caught) }
            return sub { };
        },
        sub ($result) { $value = $result; $finished = true },
        sub ($caught) { $error = $caught; $finished = true }
    );
    die $error if defined $error;
    LibTmux::X::Transport->throw(
        message => 'synchronous executor did not finish')
        unless $finished;
    return $value;
}
sub cmd ($self, @argv) { $self->_run($self->operation('cmd', argv => \@argv)) }

sub listings ($self, $kind) {
    $self->_run($self->operation('listings', kind => $kind));
}

sub batch ($self, $requests) {
    $self->_run($self->operation('batch', requests => $requests));
}

sub attach_argv ($self, %args) {
    $self->_validate_options('attach_argv', \%args);
    my $id = $args{session};
    LibTmux::X::InvalidArgument->throw(
        message => 'attach_argv needs a session ID')
        unless defined($id) && $id =~ /\A\$[0-9]+\z/;
    return [$self->_prefix, 'attach-session', '-t', $id];
}

sub execute ($self, %args) { $self->_run($self->operation('execute', %args)) }

sub new_session ($self, %args) {
    $self->_run($self->operation('new_session', %args));
}

sub new_window ($self, %args) {
    $self->_run($self->operation('new_window', %args));
}

sub split_pane ($self, %args) {
    $self->_run($self->operation('split_pane', %args));
}
sub snapshot ($self, %args) { $self->_run($self->operation('snapshot', %args)) }

sub query_panes ($self, %args) {
    $self->_run($self->operation('query_panes', %args));
}

sub explain_panes ($self, %args) {
    $self->_run($self->operation('explain_panes', %args));
}

sub rename_session ($self, %args) {
    $self->_run($self->operation('rename_session', %args));
}

sub rename_window ($self, %args) {
    $self->_run($self->operation('rename_window', %args));
}

sub link_window ($self, %args) {
    $self->_run($self->operation('link_window', %args));
}

sub unlink_window ($self, %args) {
    $self->_run($self->operation('unlink_window', %args));
}

sub move_window ($self, %args) {
    $self->_run($self->operation('move_window', %args));
}

sub select_window ($self, %args) {
    $self->_run($self->operation('select_window', %args));
}

sub select_pane ($self, %args) {
    $self->_run($self->operation('select_pane', %args));
}

sub select_layout ($self, %args) {
    $self->_run($self->operation('select_layout', %args));
}

sub resize_pane ($self, %args) {
    $self->_run($self->operation('resize_pane', %args));
}

sub set_title ($self, %args) {
    $self->_run($self->operation('set_title', %args));
}

sub send_keys ($self, %args) {
    $self->_run($self->operation('send_keys', %args));
}

sub send_text ($self, %args) {
    $self->_run($self->operation('send_text', %args));
}

sub capture_pane ($self, %args) {
    $self->_run($self->operation('capture_pane', %args));
}

sub kill_pane ($self, %args) {
    $self->_run($self->operation('kill_pane', %args));
}

sub kill_window ($self, %args) {
    $self->_run($self->operation('kill_window', %args));
}

sub kill_session ($self, %args) {
    $self->_run($self->operation('kill_session', %args));
}

sub kill_server ($self, %args) {
    $self->_run($self->operation('kill_server', %args));
}
sub clients ($self, %args) { $self->_run($self->operation('clients', %args)) }

sub detach_client ($self, %args) {
    $self->_run($self->operation('detach_client', %args));
}

sub set_option ($self, %args) {
    $self->_run($self->operation('set_option', %args));
}

sub get_option ($self, %args) {
    $self->_run($self->operation('get_option', %args));
}

sub unset_option ($self, %args) {
    $self->_run($self->operation('unset_option', %args));
}
sub set_hook ($self, %args) { $self->_run($self->operation('set_hook', %args)) }

sub show_hooks ($self, %args) {
    $self->_run($self->operation('show_hooks', %args));
}

sub set_environment ($self, %args) {
    $self->_run($self->operation('set_environment', %args));
}

sub get_environment ($self, %args) {
    $self->_run($self->operation('get_environment', %args));
}

sub unset_environment ($self, %args) {
    $self->_run($self->operation('unset_environment', %args));
}

sub set_buffer ($self, %args) {
    $self->_run($self->operation('set_buffer', %args));
}

sub show_buffer ($self, %args) {
    $self->_run($self->operation('show_buffer', %args));
}

sub delete_buffer ($self, %args) {
    $self->_run($self->operation('delete_buffer', %args));
}

# The caller's handler for each signal that has one, as code.
sub _handlers () {
    my %handler;
    for my $name (keys %SIG) {
        my $handler = $SIG{$name} // '';
        next if $name =~ /\A__/ || $handler =~ /\A(?:DEFAULT|IGNORE|)\z/;
        my ($number) = LibTmux::Program::_signal($name);
        next if (LibTmux::Program::_signal($number))[1] ne $name;
        no strict 'refs';
        $handler = \&{$handler =~ /::/ ? $handler : "main::$handler"}
            unless ref $handler;
        $handler{$name} = {number => $number, code => $handler};
    }
    return \%handler;
}

# Run code while signals are blocked. Perl calls the handler of one that came
# before as it runs, so that can die, and has to leave the mask as it was.
sub _blocked ($signals, $code) {
    my $old = POSIX::SigSet->new;
    POSIX::sigprocmask(POSIX::SIG_BLOCK(), POSIX::SigSet->new, $old);
    my ($failed, $error);
    try {
        POSIX::sigprocmask(POSIX::SIG_BLOCK(), $signals);
        $code->();
    }
    catch ($caught) { $failed = true; $error = $caught }
    POSIX::sigprocmask(POSIX::SIG_SETMASK(), $old);
    die $error if $failed;
}

# Run code with the caller's signal handlers held back, and pass it a function
# that lets them run. One that dies while tmux creates or removes a pane would
# leave a pane that nobody can name. One handler stands in for all of them
# until the end: Perl runs handlers also while it sets another one, so changing
# them in between would let a second signal through. A signal that was still
# held at the end is sent again.
#
# The exception of a handler can be lost on its way, as Perl only warns about one
# that leaves a destructor. So it is kept, and thrown when the code that the
# handlers interrupt asks for it or ends.
sub _hold ($code) {
    my $handlers = _handlers();
    my $signals =
        POSIX::SigSet->new(map { $_->{number} } values %$handlers);
    my $open = false;
    my (%held, $died);
    my $answer = sub ($name, @more) {
        if (!$open) { $held{$name} = true; return }
        try { $handlers->{$name}{code}->($name, @more) }
        catch ($error) { $open = false; $died //= [$error]; die $error }
    };
    my $check = sub { die $died->[0] if $died };
    my $let   = sub ($run = sub { }) {
        my ($value, $error, $failed);
        try {
            $open = true;
            for my $name (keys %held) { delete $held{$name}; $answer->($name) }
            $value = $run->($check);
        }
        catch ($caught) { $failed = true; $error = $caught }
        $open = false;
        $check->();
        die $error if $failed;
        return $value;
    };
    _blocked(
        $signals,
        sub {
            for my $handler (values %$handlers) {
                my $action = POSIX::SigAction->new($answer);
                $action->safe(1);
                $handler->{action} = POSIX::SigAction->new;
                POSIX::sigaction($handler->{number}, $action,
                    $handler->{action});
            }
        }
    );
    my ($value, $error, $failed);
    try { $value = $code->($let) }
    catch ($caught) { $failed = true; $error = $caught }
    _blocked(
        $signals,
        sub {
            for my $name (keys %$handlers) {

                # A handler of the caller's can have set another one.
                my $now = $SIG{$name};
                POSIX::sigaction($handlers->{$name}->@{qw(number action)})
                    if ref $now && $now == $answer;
            }
            kill $_, $$ for keys %held;
        }
    );
    die $error if $failed;
    return $value;
}

# The commands that create and remove a pane also finish when a terminal
# interrupts the whole process group.
sub _remove ($self, $program) {
    $self->_run($self->operation('close_program', program => $program), true);
}

sub start_program ($self, %args) {
    my $start = $self->operation('start_program', %args);
    return _hold(
        sub ($let) {
            my $program = $self->_run($start, true);

            # A handler that dies now takes the program from the caller.
            try { $let->() }
            catch ($error) {
                try { $self->_remove($program) }
                catch ($ignored) { }
                die $error;
            }
            return $program;
        }
    );
}

sub poll_program ($self, %args) {
    $self->_run($self->operation('poll_program', %args));
}

sub wait_program ($self, %args) {
    $self->_validate_options('wait_program', \%args);
    return _hold(
        sub ($let) {
            $let->(sub ($check) { $self->_wait($check, %args) });
        }
    );
}

sub _wait ($self, $check, %args) {
    my $deadline = exists $args{timeout} ? _now() + $args{timeout} : undef;
    my $pause    = 0.01;
    my ($ended, $known);
    while (true) {
        $check->();
        my $row;
        try {
            $ended = $self->_run(
                $self->_operation(
                    'poll_program',
                    {program => $args{program}},
                    -row => \$row
                )
            ) // $ended;
        }
        catch ($error) {
            return $ended if $ended;
            die $error;
        }
        my $now  = _now();
        my $late = defined $deadline && $now >= $deadline;
        $known //= $now if $ended;
        return $ended
            if $ended
            && ($late
            || LibTmux::Program::_settled($row, $now - $known,
                defined $deadline));
        LibTmux::X::Timeout->throw(
            message => 'program still runs after the wait timeout')
            if $late;
        my $left = defined $deadline ? $deadline - $now : $pause;
        select undef, undef, undef, $left < $pause ? $left : $pause;
        $pause = $pause < 0.1 ? $pause * 2 : 0.2;
    }
}

sub capture_program ($self, %args) {
    $self->_run($self->operation('capture_program', %args));
}

sub terminate_program ($self, %args) {
    $self->_run($self->operation('terminate_program', %args));
}

sub close_program ($self, %args) {
    $self->_run($self->operation('close_program', %args));
}

sub run_program ($self, %args) {
    $self->_validate_options('run_program', \%args);
    my %wait =
        map { $_ => delete $args{$_} } grep { exists $args{$_} } 'timeout';
    my %screen = map { $_ => delete $args{$_} }
        grep { exists $args{$_} } qw(lines max_bytes);
    my $start = $self->operation('start_program', %args);
    return _hold(
        sub ($let) {
            my $program = $self->_run($start, true);
            my ($result, $failure);
            my $finish = sub {
                my $exit = $self->wait_program(program => $program, %wait);
                my $screen =
                    $self->capture_program(program => $program, %screen);
                return {%$exit, %$screen, cleanup_error => undef};
            };
            try { $result = $let->($finish) }
            catch ($error) { $failure = $error }

            # Remove the pane on every path. A removal that fails takes nothing
            # from what the run already knows.
            try { $self->_remove($program) }
            catch ($error) { $result->{cleanup_error} = $error }
            die $failure if defined $failure;
            return $result;
        }
    );
}

=head1 NAME

LibTmux::Server - Explicit tmux acquisition and commands

=head1 SYNOPSIS

    use v5.44;
    use LibTmux::Server;
    my $server = LibTmux::Server->new(socket_name => 'application');
    my $snapshot = $server->snapshot;
    my $pane = $snapshot->panes->first;
    say $server->capture_pane(pane => $pane) if defined $pane;

=head1 What is on here

The wrapper holds connection settings and no tmux state, and its methods fall
into the groups below.

B<Connecting.> Describe one tmux socket by name or path, or leave both unset to
follow C<LIBTMUX_SOCKET_PATH>, C<LIBTMUX_SOCKET>, C<TMUX>, or tmux's default
socket. Construction runs nothing, so the daemon need not be running yet.
Dropping the wrapper never stops it.

L<new|/new>

B<Capturing and querying.> Read the server into a graph of sessions, windows,
panes, and clients. A snapshot or selection keeps what it observed; capture
again to see later changes.

=over 4

=item Capture the whole graph: L<snapshot|/snapshot>

=item List raw records: L<listings|/listings>

=item Find panes by criteria: L<query_panes|/query_panes>, L<explain_panes|/explain_panes>

=item See attached clients: L<clients|/clients>

=back

B<Creating.> Start a detached session, add a window to a session, or split a
pane. Each method returns the new object as a captured handle, which later
calls accept as a target in place of its ID string.

L<new_session|/new_session>, L<new_window|/new_window> and L<split_pane|/split_pane>

B<Driving a pane.> Send named keys or literal text to a pane and read its screen
back. Acceptance does not prove the application consumed the input, so wait for
something the application shows before relying on the output.

=over 4

=item Send keys by name: L<send_keys|/send_keys>

=item Send literal text: L<send_text|/send_text>

=item Read the screen: L<capture_pane|/capture_pane>

=back

B<Running a program.> Start a program from an argument array in a pane this
library creates, wait for it to exit, and read its exit code or signal and the
end of its output. The program keeps its pane after it exits, so a program that
exits at once is still read. Closing removes that pane and nothing else. These
methods need tmux 3.7 or newer: on an older daemon each one throws
L<LibTmux::X/Unsupported> and changes nothing.

=over 4

=item Run to the end and clean up: L<run_program|/run_program>

=item Start and observe: L<start_program|/start_program>, L<poll_program|/poll_program>, L<wait_program|/wait_program>, L<capture_program|/capture_program>

=item End and remove: L<terminate_program|/terminate_program>, L<close_program|/close_program>

=back

B<Arranging.> Rename, link, move, select, and resize what exists. Each method
returns C<undef> once tmux accepts the command and leaves captured objects as
they were. Window operations that depend on a session take a
L<LibTmux::WindowLink>, because a physical window alone cannot say which link is
active.

=over 4

=item Rename or title: L<rename_session|/rename_session>, L<rename_window|/rename_window>, L<set_title|/set_title>

=item Link and move windows: L<link_window|/link_window>, L<unlink_window|/unlink_window>, L<move_window|/move_window>

=item Select and resize: L<select_window|/select_window>, L<select_pane|/select_pane>, L<select_layout|/select_layout>, L<resize_pane|/resize_pane>

=back

B<Removing.> Destroy a pane, a window with all its links, a session, or the
whole daemon. To drop one link and keep the window, use
L<unlink_window|/unlink_window>. L<kill_server|/kill_server> can stop a daemon
you borrowed, so call it only on purpose.

L<kill_pane|/kill_pane>, L<kill_window|/kill_window>, L<kill_session|/kill_session> and L<kill_server|/kill_server>

B<Options, hooks, and environment.> Read, set, and unset options at session,
window, pane, or server scope. A hook takes a tmux command string, not an
argument vector. Setting the environment leaves running pane processes
unchanged.

=over 4

=item Options: L<set_option|/set_option>, L<get_option|/get_option>, L<unset_option|/unset_option>

=item Hooks: L<set_hook|/set_hook>, L<show_hooks|/show_hooks>

=item Environment: L<set_environment|/set_environment>, L<get_environment|/get_environment>, L<unset_environment|/unset_environment>

=back

B<Buffers.> Load bytes into a named tmux buffer through stdin, read them back
with embedded NUL bytes intact, and delete the buffer. The daemon owns a buffer
until you delete it.

L<set_buffer|/set_buffer>, L<show_buffer|/show_buffer> and L<delete_buffer|/delete_buffer>

B<Clients and terminals.> Build the argument array that attaches a terminal you
own, or ask an attached client to detach. The capture transport never allocates
a TTY, so starting and observing the attached process is your program's job.

=over 4

=item Attach a terminal: L<attach_argv|/attach_argv>

=item Detach a client: L<detach_client|/detach_client>

=back

B<Commands and batches.> Run any tmux command the named methods leave out, or
run several in order. L<execute|/execute> returns a nonzero exit as a result,
while L<cmd|/cmd> throws on it. A batch has no rollback.

=over 4

=item Run one command: L<execute|/execute>, L<cmd|/cmd>

=item Run several in order: L<batch|/batch>

=item Prepare a request without running it: L<operation|/operation>

=back

=head1 CONTRACT

Construction and planning perform no I/O. Acquisition and mutation are explicit,
bounded operations. Captured L<LibTmux::Snapshot> entities retain their observed
graph; mutations do not refresh them. Acquire another snapshot to observe changes.
Connection settings remain owned by the server wrapper; destroying it never
kills a tmux daemon. See the L<orchestration guide|https://github.com/libtmux/libtmux-perl/blob/master/docs/orchestration.md>.

Physical entity targets accept stable ID strings or generation-checked handles.
Session-relative window operations require L<LibTmux::WindowLink>. Checks across
subprocesses are optimistic rather than transactional. Single-quote session IDs
such as C<'$1'> to avoid interpolating a Perl capture variable.

=head1 ERRORS

Invalid arguments throw L<LibTmux::X/InvalidArgument> before dispatch. Acquisition
and checked commands propagate typed L<LibTmux::X> failures, including missing
executables, absent daemons, vanished targets, stale handles, codec errors,
timeouts, and output limits. Failures never become empty selections. Cancellation
or a timeout after dispatch does not prove nonexecution or roll back effects.

An exception that a signal handler of yours throws during a call is rethrown as
it is. Perl drops one that arrives while a destructor runs, and warns about it;
L</wait_program> and L</run_program> rethrow that one too.

=head1 METHODS

=head2 new

C<new(executable =E<gt> tmux, socket_nameE<verbar>socket_path =E<gt> string, timeout =E<gt> seconds, max_output =E<gt> bytes, config_file =E<gt> path, env =E<gt> hashref)>.

Return a new server wrapper without I/O. Select C<socket_name> or
C<socket_path>, never both; explicit options take precedence without reading
selector environment variables. When neither is given, C<new> checks the
effective environment (C<env> merged over C<%ENV>): C<LIBTMUX_SOCKET_PATH>
selects C<-S> and ignores C<LIBTMUX_SOCKET>, else C<LIBTMUX_SOCKET> selects
C<-L>, else a socket path before the first comma in C<TMUX> selects C<-S>,
else neither C<-S> nor C<-L> is passed so tmux uses its default socket. Empty
or whitespace-only values count as unset; other values are used untrimmed, and
relative socket paths resolve against the current directory at construction.
Defaults are executable C<tmux>, timeout 5 seconds, and an 8 MiB combined
retained-output limit. When C<timeout> is omitted or C<undef>, the library
never stops a running tmux client and waits up to 60 seconds for chained and
program record commands before leaving the client to finish. When C<max_output>
is omitted or C<undef>, excess output is discarded while draining so the client
is not stopped. C<env> is copied; child processes clear C<TMUX> and
C<TMUX_PANE>, and unblock C<SIGCHLD> so a new tmux daemon can reap pane exits.
Invalid configuration throws L<LibTmux::X/InvalidArgument>.

    my $server = LibTmux::Server->new(socket_name => 'application');

=head2 execute

C<execute(argv =E<gt> arrayref, stdin =E<gt> bytes?, timeout =E<gt> seconds?, cancel_fh =E<gt> handle?)>.

Perform one raw command and return L<LibTmux::CommandResult>, including
nonzero exits. stdout and stderr remain separate octet strings. stdin is
optional bytes; cancel_fh is borrowed and remains open. Transport failures
throw typed L<LibTmux::X> with bounded partial output when available.

    my $result = $server->execute(argv => ['list-sessions']);

=head2 cmd

C<cmd(@literal_arguments)>.

Perform one checked literal tmux command and return L<LibTmux::CommandResult>.
No shell wrapper or implicit tmux command list is used. Nonzero exits throw
L<LibTmux::X/Command> or a more specific target/server error; transport
failures propagate.

    my $result = $server->cmd('display-message', '-p', '#{version}');

=head2 new_session

C<new_session(name =E<gt> string, command =E<gt> arrayref?, shell_command =E<gt> string?, width =E<gt> integer?, height =E<gt> integer?, cwd =E<gt> bytes?, environment =E<gt> hashref?)>.

Create a detached session and return its captured L<LibTmux::Session>. command
is a literal argument vector; shell_command explicitly requests a shell and is
mutually exclusive. Omitting both uses tmux's default command. cwd is path
octets; environment supplies NAME/value pairs to the first process. Performs
I/O. If creation succeeds but acquisition fails, L<LibTmux::X/Creation>
retains the known generation-scoped creation receipt and cause.

    my $session = $server->new_session(name => 'application', command => ['/bin/cat']);

=head2 new_window

C<new_window(session =E<gt> SessionE<verbar>session_id, name =E<gt> string?, command =E<gt> arrayref?, shell_command =E<gt> string?, cwd =E<gt> bytes?, environment =E<gt> hashref?)>.

Create a detached physical window in the selected session and return its
captured L<LibTmux::Window>. command, shell_command, cwd, and environment
follow L</new_session>. The new link uses tmux's next available index.
Performs I/O; L<LibTmux::X/Creation> preserves known effects if subsequent
acquisition fails.

    my $window = $server->new_window(session => $session, name => 'logs', command => ['/bin/cat']);

=head2 split_pane

C<split_pane(pane =E<gt> PaneE<verbar>pane_id, horizontal =E<gt> boolean?, command =E<gt> arrayref?, cwd =E<gt> bytes?, environment =E<gt> hashref?)>.

Split the targeted pane and return the new captured L<LibTmux::Pane>.
horizontal selects side-by-side placement; false uses tmux's vertical split.
command, shell_command, cwd, and environment follow L</new_session>. Performs
I/O; creation/acquisition failures follow L<LibTmux::X/Creation>.

    my $other = $server->split_pane(pane => $pane, horizontal => true, command => ['/bin/cat']);

=head2 snapshot

C<snapshot()>.

Perform strict graph acquisition and return L<LibTmux::Snapshot>. Physical
windows/panes appear once; L<LibTmux::WindowLink> retains each contextual
association. Capture start/end describe an observation interval, not an atomic
transaction. Acquisition, unsupported capabilities, and incomplete topology
throw typed L<LibTmux::X>; no partial snapshot is returned.

    my $snapshot = $server->snapshot;

=head2 listings

C<listings(kind)>.

Perform acquisition and return a fresh unblessed array reference of contextual
hash records in tmux order, preserving duplicate physical identities. kind is
session, window, pane, or client. An attached-client listing can be empty.
Records are detached values; L</snapshot> normalizes the graph.
Acquisition/codec failures propagate through L<LibTmux::X>.

    my $rows = $server->listings('window');

=head2 query_panes

C<query_panes(where =E<gt> criteriaE<verbar>Filter?, pushdown =E<gt> autoE<verbar>neverE<verbar>require?, native_filter =E<gt> string?, on_verification =E<gt> coderef?)>.

Acquire and return a new L<LibTmux::PaneSelection> in captured physical-pane
order. where accepts a hash reference or L<LibTmux::Filter>. auto verifies
safe scalar candidates after complete local evaluation; never disables the
native comparison. The default auto costs one extra command and supervisor
when lowering is available; it does not reduce acquisition. Select never when
only the captured answer is needed. require throws L<LibTmux::X/Unsupported>
unless lowering is exact, or L<LibTmux::X/QueryMismatch> on disagreement.
native_filter is an exclusive expert escape hatch. Empty successful matches
remain a typed selection; acquisition/evaluation failures propagate.

C<on_verification> receives one detached report hashref in void context after a
successful decision, including auto fallback. It runs inline once; its return
is ignored and exceptions propagate unchanged unless the operation has already
been cancelled. Cancellation suppresses subsequent result/error delivery.
Failed queries do not invoke it. Report edits cannot change the returned selection. See
L</VERIFICATION REPORT> and L</explain_panes>.

    my $panes = $server->query_panes(where => {active => true}, pushdown => 'auto');

=head2 explain_panes

C<explain_panes(where =E<gt> criteriaE<verbar>Filter, pushdown =E<gt> policy?)>.

Validate criteria and return an inspectable L<LibTmux::QueryPlan> without I/O
or mutation. The plan records required fields/relations, source commands,
residuals, and conditional daemon capability needs. Invalid criteria throw
L<LibTmux::X/InvalidFilter>. Executing L</query_panes> discovers the connected
generation and capabilities.

    my $plan = $server->explain_panes(where => {width => {-gte => 120}});

=head2 rename_session

C<rename_session(session =E<gt> SessionE<verbar>session_id, name =E<gt> string)>.

Rename the selected L<LibTmux::Session> using a literal name. Existing
captured handles keep the old observed name; use L</snapshot> to observe the
change.

Returns C<undef> after command acceptance. Performs I/O; failures propagate
through L<LibTmux::X>. Captured objects are not modified.

    $server->rename_session(session => $session, name => 'application');

=head2 rename_window

C<rename_window(window =E<gt> WindowE<verbar>window_id, name =E<gt> string)>.

Rename the physical L<LibTmux::Window> across all its links. Names remain
literal rather than expanding tmux formats. Captured handles keep their
observed name.

Returns C<undef> after command acceptance. Performs I/O; failures propagate
through L<LibTmux::X>. Captured objects are not modified.

    $server->rename_window(window => $window, name => 'logs');

=head2 link_window

C<link_window(window =E<gt> WindowE<verbar>window_id, session =E<gt> SessionE<verbar>session_id, index =E<gt> integer?)>.

Add an association from a physical L<LibTmux::Window> to a
L<LibTmux::Session>. index is optional; conflicts remain command failures.
Existing associations are preserved. Inspect new L<LibTmux::WindowLink>
records through L</snapshot>.

Returns C<undef> after command acceptance. Performs I/O; failures propagate
through L<LibTmux::X>. Captured objects are not modified.

    $server->link_window(window => $window, session => $session, index => 4);

=head2 unlink_window

C<unlink_window(link =E<gt> WindowLinkE<verbar>session_id:index)>.

Remove exactly one L<LibTmux::WindowLink>, given a captured link or
session_id:index string. Removing the final link can destroy its physical
window; other linked associations retain their context.

Returns C<undef> after command acceptance. Performs I/O; failures propagate
through L<LibTmux::X>. Captured objects are not modified.

    $server->unlink_window(link => $link);

=head2 move_window

C<move_window(link =E<gt> WindowLinkE<verbar>session_id:index, session =E<gt> SessionE<verbar>session_id, index =E<gt> integer?)>.

Move one contextual L<LibTmux::WindowLink> into the destination session/index.
Other links of the physical window keep their own associations. Use
L</link_window> to add an association without moving one.

Returns C<undef> after command acceptance. Performs I/O; failures propagate
through L<LibTmux::X>. Captured objects are not modified.

    $server->move_window(link => $link, session => $session, index => 4);

=head2 select_window

C<select_window(link =E<gt> WindowLinkE<verbar>session_id:index)>.

Select a L<LibTmux::WindowLink> within its session. A physical window alone
cannot identify session-relative active state. Capture again through
L</snapshot> to observe the selected link.

Returns C<undef> after command acceptance. Performs I/O; failures propagate
through L<LibTmux::X>. Captured objects are not modified.

    $server->select_window(link => $link);

=head2 select_pane

C<select_pane(pane =E<gt> PaneE<verbar>pane_id)>.

Change the active L<LibTmux::Pane> of its physical window. This differs from
selecting a session's L<LibTmux::WindowLink>.

Returns C<undef> after command acceptance. Performs I/O; failures propagate
through L<LibTmux::X>. Captured objects are not modified.

    $server->select_pane(pane => $pane);

=head2 select_layout

C<select_layout(window =E<gt> WindowE<verbar>window_id, layout =E<gt> string)>.

Apply an unambiguous predefined layout name or a checksum-prefixed native
layout to a L<LibTmux::Window>. Unknown or ambiguous predefined names throw
L<LibTmux::X/InvalidArgument> before dispatch, including on tmux 3.3a. Native
custom-layout validation remains tmux's responsibility.

Returns C<undef> after command acceptance. Performs I/O; failures propagate
through L<LibTmux::X>. Captured objects are not modified.

    $server->select_layout(window => $window, layout => 'tiled');

=head2 resize_pane

C<resize_pane(pane =E<gt> PaneE<verbar>pane_id, width =E<gt> positive_integer?, height =E<gt> positive_integer?)>.

Resize a L<LibTmux::Pane> to the supplied positive width and/or height. tmux's
layout constraints may affect the resulting dimensions; inspect another
L<LibTmux::Snapshot> for observed values.

Returns C<undef> after command acceptance. Performs I/O; failures propagate
through L<LibTmux::X>. Captured objects are not modified.

    $server->resize_pane(pane => $pane, width => 100);

=head2 set_title

C<set_title(pane =E<gt> PaneE<verbar>pane_id, title =E<gt> string)>.

Set a L<LibTmux::Pane> title. Literal input is protected from format
expansion; tmux's own title sanitization remains observable in a new
L<LibTmux::Snapshot>.

Returns C<undef> after command acceptance. Performs I/O; failures propagate
through L<LibTmux::X>. Captured objects are not modified.

    $server->set_title(pane => $pane, title => 'build.v2');

=head2 send_keys

C<send_keys(pane =E<gt> PaneE<verbar>pane_id, keys =E<gt> arrayref)>.

Send the array's named keys in order to a L<LibTmux::Pane>. tmux interprets
key names; arguments beginning with a dash remain key operands. An empty array
sends no keys. Acceptance does not prove the pane application consumed input.
Use L</send_text> for literal text.

Returns C<undef> after command acceptance. Performs I/O; failures propagate
through L<LibTmux::X>. Captured objects are not modified.

    $server->send_keys(pane => $pane, keys => ['Enter']);

=head2 send_text

C<send_text(pane =E<gt> PaneE<verbar>pane_id, text =E<gt> stringE<verbar>bytes, enter =E<gt> boolean?)>.

Send literal text/bytes to a L<LibTmux::Pane>, then optionally send Enter.
Empty text is permitted. Acceptance does not prove application completion. Use
an application-specific observable handshake before relying on output;
L</capture_pane> reads observed terminal content.

Returns C<undef> after command acceptance. Performs I/O; failures propagate
through L<LibTmux::X>. Captured objects are not modified.

    $server->send_text(pane => $pane, text => 'hello', enter => true);

=head2 capture_pane

C<capture_pane(pane =E<gt> PaneE<verbar>pane_id, start =E<gt> integer?, end =E<gt> integer?)>.

Read a L<LibTmux::Pane> and return raw terminal octets, including tmux's final
newline. Optional start/end select native history rows; no UTF-8 replacement
is performed. This I/O reads current observed content without waiting for
application work. Command/transport failures propagate through L<LibTmux::X>.

    my $bytes = $server->capture_pane(pane => $pane, start => -20);

=head2 start_program

C<start_program(command =E<gt> arrayref, session =E<gt> SessionE<verbar>session_id?, cwd =E<gt> path?, environment =E<gt> hashref?, width =E<gt> columns?, height =E<gt> rows?)>.

Start C<command> in a new pane and return a L<LibTmux::Program> handle. The
array is the program and its arguments exactly as given: no shell reads them,
so spaces, C<$>, empty strings and a trailing C<;> arrive unchanged, and a
one-element array runs that executable with no arguments. Without C<session>
the pane is the only one of a new detached session, which C<width> and
C<height> size; with C<session> it is a new window of that session. C<cwd>
sets the starting directory passed to tmux; if C<chdir> fails, tmux falls back
to the home directory and then C</>
(L<spawn.c|https://github.com/tmux/tmux/blob/3.7c/spawn.c#L382-L387>,
L<3.8|https://github.com/tmux/tmux/blob/3.8/spawn.c#L469-L474>).

tmux executes the program itself, so nothing else writes to its terminal.
C</usr/bin/env> starts it instead when the array has one element, which tmux
would hand to a shell, or when C<environment> names C<PATH>, C<PWD>, C<SHELL>
or C<TMUX_PANE>, which tmux would set itself. It writes nothing unless it
cannot execute the program, and C<environment> acts on the program alone, not
on C<env>. A loader variable in tmux's own environment, such as
C<LD_PRELOAD>, acts on both. C<env> cannot start a program whose name is C<->
or holds C<=>; that throws L<LibTmux::X/InvalidArgument>.

A program name without a slash is looked up in the C<PATH> this process runs
tmux with, not in the daemon's, or in the one C<environment> names.

The pane is created around a placeholder, a shell that waits, with
C<remain-on-exit> on, and only then becomes the program, so the pane and the
exit evidence outlive a program that exits at once. Merged stdout and stderr
are rendered by the terminal; there is no separate byte stream. Send input to
L<LibTmux::Program/pane_id> with L</send_text> or L</send_keys>.

C<environment> gives NAME/value pairs to the program, unchanged also for names
a shell uses itself, such as C<IFS>. A name is made of letters, digits and
underscores and starts with no digit; another one throws
L<LibTmux::X/InvalidArgument>. Each pair is an argument
of the tmux command that starts it, so this host's process list shows the
values while that command runs. tmux keeps the arguments of the process it
starts as long as the pane exists, in C<#{pane_start_command}> and in the pane
option C<@libtmux_program> this method sets: those are the program's own, and
also the pairs where C<env> starts it. tmux also keeps every command in its
message log, so C<tmux show-messages> shows the values of C<environment> and the
arguments of the program, also after the pane is closed, until C<message-limit>
newer messages have replaced them or the server ends. Do not pass a secret this
way.

A program that cannot be executed does not fail the start; it reads as a
program that exited. Where tmux executes it, L</wait_program> returns
C<exit_code> 1 and there is no output: tmux reports no reason. Where C<env>
does, C<exit_code> is 127 for a program that is not found and 126 for one that
is found and cannot be executed, and L</capture_program> shows the reason
C<env> printed.

The connected daemon must provide the C<program-owned> capability, which
starts at tmux 3.7. An older daemon throws
L<LibTmux::X/Unsupported> before any session, window or pane is created, and
so does an older executable when no daemon runs yet.

A hook of yours that one of these tmux commands sets off runs in the same
call. It can print, fail or take its time: the start goes by what tmux answers
and still returns the program. A pane such a hook adds is not the program's
and stays after L</close_program>, with its window and session.

On tmux 3.7 to 3.7c an explicit C<timeout> or C<max_output> passed to L</new>,
a cancelled Future or the end of this process can end the tmux server, with
every session. When a C<run-shell> job of a hook of yours still runs for that
command, and then prints something or fails, tmux reports that to a command
that is gone, and crashes
(L<cmd-run-shell.c|https://github.com/tmux/tmux/blob/3.7c/cmd-run-shell.c#L78-L105>,
L<cmd_run_shell_callback|https://github.com/tmux/tmux/blob/3.7c/cmd-run-shell.c#L246-L294>).
This applies to every command a program method sends, not only to one hook.
The library's own defaults never stop a tmux client: without an explicit
C<timeout> in L</new>, chained and record commands wait up to 60 seconds and
then leave the client to finish; without an explicit C<max_output>, excess
output is discarded without closing the pipe. The command that removes a
program's pane is never stopped even under explicit limits, as
L</close_program> describes. Under an explicit limit, give C<timeout> in L</new>
more time than such a job takes, or keep the job silent and let it exit with 0.

A failure after the pane exists removes it and rethrows. The placeholder bears
a mark of its own, so the pane is found even when tmux cuts its answer off, as
it does from 3.7 when a format takes more than 100 ms
(L<format.c|https://github.com/tmux/tmux/blob/3.7/format.c#L124-L125>), or
gives none before the command timeout. The pane stays when tmux does not
answer the removal either. A daemon that takes the socket during the start
throws L<LibTmux::X/StaleReference>, and its panes are left alone.

Signal handlers of yours do not run during the start, and run right after it.
When one of them dies, the pane is removed and its exception rethrown. Once you
have the handle the pane is yours to close. A signal without a handler, or a
handler that calls C<exit>, ends this process and can leave the pane.

    my $program = $server->start_program(command => ['make', 'test']);

versionadded: 0.004

=head2 poll_program

C<poll_program(program =E<gt> Program)>.

Return how the L<LibTmux::Program> ended, or C<undef> while it still runs.
The answer is a hash reference with C<exit_code>, C<signal> and
C<signal_name>. An ordinary exit sets C<exit_code> and leaves the signal keys
C<undef>; a program ended by a signal sets C<signal> to its number and
C<signal_name> to its name without C<SIG>, and leaves C<exit_code> C<undef>.
A program that closed its terminal and still runs has not ended.

Performs one read, and asks again when tmux cuts its answer off. A removed
pane throws L<LibTmux::X/NoSuchTarget> and a restarted daemon throws
L<LibTmux::X/StaleReference>. A daemon older than tmux 3.7 throws
L<LibTmux::X/Unsupported>, here and in every method that takes a
L<LibTmux::Program>, and the pane is left as it was.

A pane in which somebody else ran C<respawn-pane> holds another process, whose
exit is not the program's, or none after C<respawn-pane -E>. This method,
L</wait_program>, L</capture_program> and L</close_program> then throw
L<LibTmux::X/StaleReference> and leave the pane alone, and so does every later
call with the handle, also once the other process has ended or the pane is gone.
They compare the command and the process ID of the pane with those of the
program.

From 3.8 tmux forgets the ID when the process ends
(L<format.c|https://github.com/tmux/tmux/blob/3.8/format.c#L2580-L2585>), so a
respawn with the program's own command, or with none, is noticed there only by a
call while the new process runs. Without such a call its exit and output are
reported as the program's, and L</close_program> removes the pane. On 3.8 itself
a pane emptied while the program runs still passes for the program's too, and
the end reported is the program's own.

The exit is exact, and the last output may still be on its way; give it time
with L</wait_program>.

    my $exit = $server->poll_program(program => $program);

versionadded: 0.004

=head2 wait_program

C<wait_program(program =E<gt> Program, timeout =E<gt> seconds?)>.

Poll the L<LibTmux::Program> until it ends and return the hash reference
L</poll_program> describes. Without C<timeout> the wait has no deadline.
C<timeout> is a number of seconds above zero and at most 86400; another value
throws L<LibTmux::X/InvalidArgument>. When C<timeout> passes first the method
throws L<LibTmux::X/Timeout> and leaves the program running, so wait again,
call L</terminate_program>, or call L</close_program>.

When the program has ended, tmux can still be reading what it left in its
terminal. The wait returns once the terminal has closed, and at the latest half
a second after it saw the exit, or at C<timeout>: a child of the program can
keep the terminal open for as long as it runs. Under heavy load the end of the
output can arrive later still.

While a C<pipe-pane> is open on the pane, the wait gives it until C<timeout>, or
30 seconds after the exit when there is none, to read the rest of the output.
tmux drops what it has not read by then when the pane is removed. A child that
keeps the terminal open delays the wait for as long, since tmux does not show
which of the two it waits for.

An exception from a signal handler of yours ends the wait and is rethrown.
C<%SIG> holds another handler meanwhile, as L</run_program> describes.

    my $exit = $server->wait_program(program => $program, timeout => 60);

versionadded: 0.004

=head2 capture_program

C<capture_program(program =E<gt> Program, lines =E<gt> count?, max_bytes =E<gt> count?)>.

Read the end of what the L<LibTmux::Program> printed and return a hash
reference with C<output> and C<truncated>. C<output> holds UTF-8 octets of the
rendered terminal screen from C<capture-pane -p -J>, not raw PTY bytes: at most
the last C<lines> rows, default 2000 (requests above C<2**31 - 1> are clamped to
C<INT_MAX>, because tmux ignores C<-S> below C<INT_MIN>,
L<cmd-capture-pane.c|https://github.com/tmux/tmux/blob/3.3a/cmd-capture-pane.c#L136-L139>,
L<3.7c|https://github.com/tmux/tmux/blob/3.7c/cmd-capture-pane.c#L196-L200>),
and at most the last C<max_bytes> octets, default 1 MiB, starting at a row when
one fits. Blank rows after the last text are dropped. C<truncated> is true when
rows or octets were left out, and when the program left the terminal on its
alternate screen, which covers the last rows printed before it. What a program
showed there is gone once it leaves that screen, and nothing tells so.

What C<capture-pane -p -J> keeps and drops:

=over 4

=item SGR, OSC, and DCS sequences: dropped (C<-e> is not passed, so
C<GRID_STRING_WITH_SEQUENCES> is off,
L<cmd-capture-pane.c|https://github.com/tmux/tmux/blob/3.7c/cmd-capture-pane.c#L232-L240>).

=item Invalid UTF-8 bytes (such as C<0xff>): replaced with U+FFFD
(C<\xef\xbf\xbd>) by tmux
(L<input.c|https://github.com/tmux/tmux/blob/3.7c/input.c#L783-L793>,
L<3.8|https://github.com/tmux/tmux/blob/3.8/input.c#L783-L793>).

=item Wide CJK characters and combining marks: preserved as UTF-8 bytes;
padding cells for wide glyphs are skipped
(L<grid.c|https://github.com/tmux/tmux/blob/3.7c/grid.c#L1118-L1119>).

=item Bare carriage return (C<\r>) and cursor controls (C<\x08>, C<\x0b>,
C<\x0c>): interpreted by tmux's terminal emulator as cursor movement (C<\r>
overwrites the current row) rather than emitted verbatim in the grid.

=item Tabs: preserved as C<\t>
(L<grid.c|https://github.com/tmux/tmux/blob/3.7c/grid.c#L1129-L1135>).

=item Trailing spaces: preserved, because C<-J> omits
C<GRID_STRING_TRIM_SPACES>
(L<cmd-capture-pane.c|https://github.com/tmux/tmux/blob/3.7c/cmd-capture-pane.c#L232-L240>).

=item Wrapped rows: joined into one logical line, so a history of long lines
gives fewer than C<lines>.

=item Byte cuts (C<max_bytes>): when a cut lands inside a line, leading UTF-8
continuation bytes (C<0x80>-C<0xbf>) are dropped so the slice is codepoint-safe
(not grapheme-safe: a cut can land between a base character and a combining
mark).

=back

tmux first sends all rows that C<lines> asks for, and C<max_bytes> cuts them
here. When they exceed C<max_output> of L</new>, 8 MiB by default, the method
throws L<LibTmux::X/OutputLimit>, and L</run_program> does too, without the exit
it has read. Raise C<max_output> along with C<lines>.

C<truncated> is also true when the program has ended and tmux has not yet read
its terminal empty: the end of the output can then be missing. A child that
prints without a pause keeps it so.

Rows that scrolled past the C<history-limit> of the pane are gone, and so are
rows that somebody, or the program, cleared from the history. C<truncated> is
true when that can have happened, and always for a pane that keeps no history.

From 3.8 tmux counts the rows it drops, and how often the history was cleared
or wrapped to another width
(L<tmux.1|https://github.com/tmux/tmux/blob/3.8/tmux.1#L7357-L7362>). It counts
the last two as one, so once rows have scrolled, a pane whose width changes, as
when a client with another terminal attaches, reads as truncated too.

tmux 3.7 counts nothing and drops a tenth of a full history at a time
(L<grid.c|https://github.com/tmux/tmux/blob/3.7/grid.c#L384-L445>). There
C<truncated> is true when the history can have been filled to more than nine
tenths at the size and limit the pane started with. It stays false for a
history that somebody cleared, and for one that dropped rows only while the
pane was narrower, or its limit lower, than at the start.

No release tells every loss. When the pane gets lower, as when a client with a
smaller terminal attaches, tmux first deletes the rows below the cursor, and it
counts neither those nor the ones it then moves to the history
(L<screen.c|https://github.com/tmux/tmux/blob/3.7/screen.c#L409-L434>).

What a hook of yours on C<capture-pane> prints is in C<output>.

The read works while the program runs and after it exits, until
L</close_program>.

What a child of the program prints is in C<output> too, as far as tmux has read
it by then.

The end of a program's output can be missing when the program exits right
after writing, and no tmux release that runs a program rules it out. In two
counts of 1,000 runs on each of tmux 3.7, 3.7c and 3.8, on a busy Linux host, a
program that printed 5,000 lines and exited lost the end 9 to 33 times, and in
some of those runs nearly all of its output. Where every line matters, have
the program write to a file.

tmux closes the pane's terminal when it collects the program
(L<server-fn.c|https://github.com/tmux/tmux/blob/3.7/server-fn.c#L325-L334>),
after it has looked for output still pending there
(L<window.c|https://github.com/tmux/tmux/blob/3.7/window.c#L372-L384>). tmux
3.7 is the first release that looks on every pane
(L<CHANGES|https://github.com/tmux/tmux/blob/3.7/CHANGES?plain=1#L50>);
before it the end is often lost, which is why these methods need 3.7. The exit
code and signal that L</wait_program> reports are exact.

    my $screen = $server->capture_program(program => $program, lines => 50);

versionadded: 0.004

=head2 terminate_program

C<terminate_program(program =E<gt> Program, signal =E<gt> name?)>.

Send a signal, C<TERM> by default, to the process the L<LibTmux::Program>
started, and return true. Return false without signalling when the program has
already ended, and false when its process is gone by the time the signal is
sent. The signal goes to that one process on this host, not to its children,
and the pane stays; follow with L</wait_program> to read how the program
ended. An unknown signal name throws L<LibTmux::X/InvalidArgument>.

The process is the one tmux started, by the ID and start time recorded then,
not what the pane holds now. So a program that closed its terminal is still
signalled, and a process that somebody else put in the pane, or that got the
ID later, never is. In a pane that somebody else respawned a program that still
runs is signalled as well; when it is gone, or F</proc> does not show it, the
method throws L<LibTmux::X/StaleReference>, as L</poll_program> does.

The start time comes from F</proc>, and the tmux server compares its PID
namespace with ours in an C<if-shell> job. When F</proc> does not show the
processes of this tmux server, as for a daemon in another container, the method throws
L<LibTmux::X/Transport> and signals nothing. A signal the system refuses to
deliver, as for a process that now runs as another user, throws
L<LibTmux::X/Transport> too.

    $server->terminate_program(program => $program, signal => 'INT');

versionadded: 0.004

=head2 close_program

C<close_program(program =E<gt> Program)>.

Remove the pane L</start_program> created. A window or session that held only
that pane goes with it; nothing else is touched. Closing twice is safe: a pane
that is already gone, with or without the daemon generation that held it,
returns C<undef>.

Removing the pane does not end every program. tmux sends no signal: it closes
the pane's terminal
(L<window.c|https://github.com/tmux/tmux/blob/3.7/window.c#L1096-L1103>), and
the system then sends C<HUP> to the program. A program that ignores C<HUP>
keeps running without a terminal, and nothing here reports it. To be sure a
program is gone, call L</terminate_program> with C<signal =E<gt> 'KILL'> and
then L</wait_program> before closing. This holds for a program that has closed
its terminal too.

Removing the pane also drops the output that a C<pipe-pane> on it has not read
yet, which cuts a log. L</wait_program> gives the pipe time.

The tmux command that removes the pane is never stopped, so a hook of yours that
it sets off can take its time and print. When that takes longer than the command
timeout of L</new>, the method looks for the pane and returns when it is gone. A
pane that is still there throws L<LibTmux::X/Timeout>, and tmux can remove it
later. The commands that read the pane before are stopped at the timeout, which
can end tmux 3.7 to 3.7c as L</start_program> describes.

A pane that somebody else respawned is not removed and throws
L<LibTmux::X/StaleReference>, as L</poll_program> describes.

    $server->close_program(program => $program);

versionadded: 0.004

=head2 run_program

C<run_program(command =E<gt> arrayref, timeout =E<gt> seconds?, lines =E<gt> count?, max_bytes =E<gt> count?, session =E<gt> SessionE<verbar>session_id?, cwd =E<gt> path?, environment =E<gt> hashref?, width =E<gt> columns?, height =E<gt> rows?)>.

Start a program as L</start_program> does, wait as L</wait_program> does, read
its output as L</capture_program> does, and always remove its pane as
L</close_program> does. Return one hash reference with C<exit_code>,
C<signal>, C<signal_name>, C<output>, C<truncated> and C<cleanup_error>. The
last is C<undef>, or the exception of a removal that failed: the other values
hold all the same, and the pane can still be there.

A failure, including L<LibTmux::X/Timeout> when C<timeout> passes, is rethrown
after the pane is removed, or after that failed too, which is not reported then.
Removing the pane ends a program that outlives its timeout only
as L</close_program> describes: one that ignores C<HUP> keeps running.

An exception from a signal handler of yours ends the wait and is rethrown in
the same way. Handlers run during the wait, and not while the pane is created or
removed: a signal that arrives then is delivered right after. A C<Ctrl-C> that
reaches the whole process group does not stop the removal. C<%SIG> holds
another handler until the method returns, and then yours again, or the one that
your handler set in the meantime. A signal without a handler, or a handler that
calls C<exit>, ends this process and leaves the pane.

C<output> can lack the end of the output of a program that exits right after
writing, and at times nearly all of it, as L</capture_program> explains.
C<exit_code>, C<signal> and C<signal_name> are exact.

Defaults, limits, and errors across the program methods:

=over 4

=item C<lines>: default 2000, positive integer, clamped to C<2**31 - 1> in C<-S>.

=item C<max_bytes>: default 1 MiB (1048576), positive integer.

=item C<timeout> (wait/run): default none (no deadline), positive decimal seconds up to 86400.

=item Poll interval: starts at 10 ms (5 ms async), doubles to 200 ms.

=item Initial pane size: tmux's default (80x24 unless configured) when C<width>/C<height> are omitted.

=item C<environment>: POSIX identifier names only, NUL-free scalars; values appear in C<ps>, pane metadata, and C<tmux show-messages>.

=item Platform: Linux x86-64 only (uses C</proc> for PID start times and PID namespace checks); Windows/ConPTY and other OSes are unqualified.

=item Errors: C<Unsupported> (below tmux 3.7), C<InvalidArgument> (bad options/names/signals), C<NoSuchTarget> (pane gone), C<NoServer> (daemon gone), C<StaleReference> (restarted daemon or respawned/emptied pane), C<Timeout>, C<OutputLimit>, C<Transport> (foreign PID namespace or signal error).

=back

    my $result = $server->run_program(command => ['sh', '-c', 'exit 7']);
    say $result->{exit_code};

versionadded: 0.004

=head2 kill_pane

C<kill_pane(pane =E<gt> PaneE<verbar>pane_id)>.

Destroy the selected L<LibTmux::Pane>. Killing a window's final pane may
destroy the physical window and its L<LibTmux::WindowLink> associations.
Previously captured records remain readable observations.

Returns C<undef> after command acceptance. Performs I/O; failures propagate
through L<LibTmux::X>. Captured objects are not modified.

    $server->kill_pane(pane => $pane);

=head2 kill_window

C<kill_window(window =E<gt> WindowE<verbar>window_id)>.

Destroy the physical L<LibTmux::Window> and every L<LibTmux::WindowLink>
referring to it. Use L</unlink_window> when removing one association is the
intended effect.

Returns C<undef> after command acceptance. Performs I/O; failures propagate
through L<LibTmux::X>. Captured objects are not modified.

    $server->kill_window(window => $window);

=head2 kill_session

C<kill_session(session =E<gt> SessionE<verbar>session_id)>.

Destroy the selected L<LibTmux::Session> and its links. Windows linked
elsewhere can survive. Captured data remains local; later mutations through
stale generation handles are checked.

Returns C<undef> after command acceptance. Performs I/O; failures propagate
through L<LibTmux::X>. Captured objects are not modified.

    $server->kill_session(session => $session);

=head2 kill_server

C<kill_server()>.

Explicitly request destruction of the connected tmux daemon. This method can
affect a borrowed server and must be called intentionally; wrapper destruction
never calls it. Successful command acceptance alone does not prove every
daemon/client process exited.

Returns C<undef> after command acceptance. Performs I/O; failures propagate
through L<LibTmux::X>. Captured objects are not modified.

    $server->kill_server;

=head2 clients

C<clients()>.

Acquire a graph and return its L<LibTmux::ClientSelection>. A daemon without
attached clients produces an empty selection. Membership is copied away from
graph storage. Acquisition failures propagate through L<LibTmux::X>;
L</detach_client> changes client state explicitly.

    my $clients = $server->clients;

=head2 attach_argv

C<attach_argv(session =E<gt> session_id)>.

Return a fresh literal argument array for a caller-owned interactive terminal
without I/O. The session target is a stable ID string; obtain it through
L<LibTmux::Session/id>. The caller owns terminal/process setup and exit
observation; the bounded capture transport does not allocate a TTY. Invalid
inputs throw L<LibTmux::X/InvalidArgument>.

    my $argv = $server->attach_argv(session => '$1');

=head2 detach_client

C<detach_client(client =E<gt> ClientE<verbar>client_name)>.

Request detachment of a captured L<LibTmux::Client> or explicit native client
name. Command acceptance can precede client-process exit; callers owning an
attached process must observe its exit separately.

Returns C<undef> after command acceptance. Performs I/O; failures propagate
through L<LibTmux::X>. Captured objects are not modified.

    $server->detach_client(client => $client);

=head2 set_option

C<set_option(name =E<gt> string, value =E<gt> stringE<verbar>integer, scope =E<gt> sessionE<verbar>windowE<verbar>paneE<verbar>server, target =E<gt> id?, global =E<gt> boolean?)>.

Set an option at explicit session/window/pane/server scope. Supply an exact
target ID for local settings or global => true for the global level. Empty and
zero values are preserved. L</get_option> controls whether inherited values
participate.

Returns C<undef> after command acceptance. Performs I/O; failures propagate
through L<LibTmux::X>. Captured objects are not modified.

    $server->set_option(scope => 'window', target => $window->id, name => '@build', value => '0');

=head2 get_option

C<get_option(name =E<gt> string, scope =E<gt> scope, target =E<gt> id?, global =E<gt> boolean?, inherited =E<gt> boolean?)>.

Read an option and return its octets, decoding tmux's quoted string values.
Literal backslashes and non-UTF-8 bytes remain distinct on older daemons.
Key, numeric and command options retain native printed syntax. Array values are
joined with newlines in native index order; an empty array returns C<''>.
Empty text and '0' remain values. C<inherited =E<gt> true> requests tmux's
C<-A> behavior; otherwise only the selected local level is queried. Performs
I/O without mutation. Native missing-option errors throw L<LibTmux::X/Command>;
malformed output throws L<LibTmux::X/Codec>. A built-in option without a local
override may produce empty output. See L</set_option> and L</unset_option>.

    my $value = $server->get_option(scope => 'window', target => $window->id, name => '@build');

=head2 unset_option

C<unset_option(name =E<gt> string, scope =E<gt> scope, target =E<gt> id?, global =E<gt> boolean?)>.

Remove the selected local/global option so inheritance can take effect. Scope
and target follow L</set_option>; removing an override differs from assigning
empty text.

Returns C<undef> after command acceptance. Performs I/O; failures propagate
through L<LibTmux::X>. Captured objects are not modified.

    $server->unset_option(scope => 'window', target => $window->id, name => '@build');

=head2 set_hook

C<set_hook(name =E<gt> hook_or_hook[index], command =E<gt> explicit_tmux_command_string, target =E<gt> session_id?, global =E<gt> boolean?)>.

Set a native hook or sparse hook[index] entry for an explicit session target
or global scope. command is deliberately a tmux command string, unlike literal
process argv. L</show_hooks> preserves native indexes/quoting rather than
inventing a flattened hook list.

Returns C<undef> after command acceptance. Performs I/O; failures propagate
through L<LibTmux::X>. Captured objects are not modified.

    $server->set_hook(target => $session->id, name => 'after-select-window[3]', command => 'display-message hook');

=head2 show_hooks

C<show_hooks(target =E<gt> session_id?, global =E<gt> boolean?)>.

Read hooks and return raw octets preserving sparse indexes and tmux quoting.
No hooks produce empty text. Performs I/O; failures propagate through
L<LibTmux::X>. See L</set_hook> for explicit command-string semantics.

    my $hooks = $server->show_hooks(target => $session->id);

=head2 set_environment

C<set_environment(name =E<gt> env_name, value =E<gt> bytes, session =E<gt> session_target?)>.

Set a literal environment value for a L<LibTmux::Session> handle or explicit
session ID, or globally when
session is omitted. Empty text and '0' remain values. Existing pane processes
are unaffected; creation-time environment belongs to L</new_session>,
L</new_window>, and L</split_pane>.
Captured handles are checked against the connected daemon generation before
dispatch; stale handles throw L<LibTmux::X/StaleReference>. Raw IDs target the
current session. The probe and mutation remain separate operations.

Returns C<undef> after command acceptance. Performs I/O; failures propagate
through L<LibTmux::X>. Captured objects are not modified.

    $server->set_environment(session => $session, name => 'BUILD', value => '0');

=head2 get_environment

C<get_environment(name =E<gt> env_name, session =E<gt> session_target?)>.

Read a session/global variable and return its octets. The native quoted
representation is parsed as data; no shell evaluates it. Literal backslashes,
newlines and non-UTF-8 bytes remain distinct. Empty text and '0' remain values.
Performs I/O without mutation; missing or explicitly unset variables throw
L<LibTmux::X/Command>, and malformed output throws L<LibTmux::X/Codec>.
Captured targets follow L</set_environment>'s generation checks.

    my $value = $server->get_environment(session => $session, name => 'BUILD');

=head2 unset_environment

C<unset_environment(name =E<gt> env_name, session =E<gt> session_target?)>.

Unset the named session/global variable. This differs from setting an empty
value; L</get_environment> reports the unset state as a command error.

Returns C<undef> after command acceptance. Performs I/O; failures propagate
through L<LibTmux::X>. Captured objects are not modified.

    $server->unset_environment(session => $session, name => 'BUILD');

=head2 set_buffer

C<set_buffer(name =E<gt> string, data =E<gt> bytes)>.

Load a named tmux buffer through stdin bytes rather than interpolating data
into a command. Empty data is permitted. L</show_buffer> retrieves bytes;
buffer ownership remains in the daemon until L</delete_buffer> or an external
change.

Returns C<undef> after command acceptance. Performs I/O; failures propagate
through L<LibTmux::X>. Captured objects are not modified.

    $server->set_buffer(name => 'application', data => "a\0b");

=head2 show_buffer

C<show_buffer(name =E<gt> string)>.

Read a named tmux buffer and return raw octets, including embedded NUL bytes.
Empty data remains an empty string. Performs I/O; a missing buffer throws
L<LibTmux::X/Command>. See L</set_buffer>.

    my $bytes = $server->show_buffer(name => 'application');

=head2 delete_buffer

C<delete_buffer(name =E<gt> string)>.

Delete the named daemon buffer loaded through L</set_buffer>. Other daemon
buffers remain untouched; later L</show_buffer> calls report absence as a
command failure.

Returns C<undef> after command acceptance. Performs I/O; failures propagate
through L<LibTmux::X>. Captured objects are not modified.

    $server->delete_buffer(name => 'application');

=head2 batch

C<batch(arrayref_of_argv)>.

Perform ordered independent literal requests and return a fresh array
reference of {result, error} records in input order. Each result is
L<LibTmux::CommandResult> or undef; each dispatch error is the original typed
L<LibTmux::X> or undef. Nonzero command exits stay raw results. An empty input
returns an empty array without command I/O. Requests are attempted in order,
without rollback or tmux command-list attribution.

    my $results = $server->batch([['display-message', '-p', '#{version}']]);

=head2 operation

C<operation($name, %arguments)> validates and copies arguments, returning one
L<LibTmux::Operation> without I/O. The optional Future facade shares this
preparation and parsing boundary. Use the named methods above for synchronous
execution. Invalid arguments or criteria throw L<LibTmux::X/InvalidArgument>
or L<LibTmux::X/InvalidFilter> before submission.

    my $operation = $server->operation('snapshot');

=head1 VERIFICATION REPORT

L</query_panes> supplies a fresh, detached hashref to C<on_verification>.
It contains no entity handles. Every ID array retains stable order; editing
the report cannot mutate captured data or the query result.

=over 4

=item C<policy>, C<status>, C<comparison>

Policy is auto, never, require, or native for the expert escape hatch. Status
is disabled (never), local (no safe lowering), agreed, disagreed, or native.
Comparison is none, exact_ids, candidate_superset, or captured_membership.
Partial lowering checks inclusion of local matches; expert queries check only
membership in the captured graph. Neither establishes full filter equivalence.

=item C<native_checked>, C<translation_exact>, C<native_filter>, C<reasons>

native_checked is Boolean. translation_exact is Boolean, or undef for never
and expert queries. native_filter is the executed expression, or undef when no
native check ran. reasons is a fresh arrayref of lowering limitations. Exact
translation and agreement between two observations are separate facts.

=item C<server_id>, C<generation>, C<daemon_version>, C<capture_start>, C<capture_end>

Identity strings and the captured interval in wall-clock seconds since the
epoch, from L<LibTmux::Snapshot/metadata>. This is not an atomic observation.

=item C<captured_ids>, C<local_ids>, C<native_ids>

captured_ids and local_ids follow physical capture order; local_ids is undef
for expert queries. native_ids holds unique IDs in native first-occurrence
order, or undef when no check ran. An empty array is an observed empty set.

=item C<missing_ids>, C<unexpected_ids>, C<uncaptured_ids>

missing_ids lists local matches absent natively, in local order. For exact
lowering, unexpected_ids lists native matches absent locally. uncaptured_ids
lists native IDs absent from the graph. The latter two follow native order;
inapplicable lists are empty. Any applicable mismatch produces disagreed.
L<LibTmux::X/QueryMismatch> carries this report for require or expert failures;
the observer is not called for a failed query. A discrepancy has no inferred
cause: concurrent changes, compiler defects and backend differences all need
investigation.

=back

=cut
