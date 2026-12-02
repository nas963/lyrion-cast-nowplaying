package Plugins::CastNowPlaying::VU;

# VU meter on the TV (VUMeter plugin, lyrion-vumeter). Levels come from the vumeterd service on this server, only for
# players running here (squeezelite with -v). While the player plays and the screen shows it, every POLL s the plugin
# takes new levels (GET /levels?player=..&since=..) and sends them to the receiver as a message { type: 'vu', f: [...] }.
# The receiver draws them with the same code as Material (receiver/vu-draw.js). The look (needles/bars), reference
# level and delay are chosen by the user in the VUMeter plugin settings (tv, ref, tvDelay).
#
# The TV cannot connect to the service on its own: the receiver is an https page, and the service is http on the local network.

use strict;
use warnings;
use utf8;

use JSON::PP ();
use Time::HiRes ();

use Slim::Networking::SimpleAsyncHTTP;
use Slim::Utils::Log;
use Slim::Utils::Timers;

use constant POLL          => 0.05;  # s between two requests
use constant PLAYERS_EVERY => 30;    # s, refresh of the list of players the service sees
use constant BACKOFF       => 30;    # s after an error

my $log = logger('plugin.castnowplaying');
my $JSON = JSON::PP->new;

my %LOCAL;          # mac (lower case) => 1: the service sees the player
my $LOCAL_AT = 0;
my $LOCAL_BUSY = 0;
my %RUN;            # mac => { since, busy, devices => sub, down_until }

# config() -> VUMeter plugin settings if VU for the TV is on, otherwise undef
sub config {
	return undef unless Plugins::VUMeter::Plugin->can('config');
	my $c = eval { Plugins::VUMeter::Plugin::config() } or return undef;
	return ($c->{tv} // 'off') eq 'off' ? undef : $c;
}

# info($mac) -> { style, ref, delay } for the message to the receiver, or undef (player not local, VU off)
sub info {
	my ($mac) = @_;
	my $c = config() or return undef;
	_refresh_players($c) if time - $LOCAL_AT > PLAYERS_EVERY;
	return undef unless $LOCAL{ lc($mac // '') };
	return { style => $c->{tv}, ref => $c->{ref} eq 'auto' ? 'auto' : $c->{ref} + 0, delay => $c->{tvDelay} + 0 };
}

sub _refresh_players {
	my ($c) = @_;
	return if $LOCAL_BUSY;
	$LOCAL_BUSY = 1;
	Slim::Networking::SimpleAsyncHTTP->new(
		sub {
			my $list = eval { $JSON->decode($_[0]->content) };
			%LOCAL = ref $list eq 'ARRAY' ? map { lc($_->{id} // '') => 1 } @$list : ();
			$LOCAL_AT = time;
			$LOCAL_BUSY = 0;
		},
		sub {
			%LOCAL = ();
			$LOCAL_AT = time;
			$LOCAL_BUSY = 0;
		},
		{ timeout => 3 },
	)->get("http://127.0.0.1:$c->{port}/players");
}

# start($client, $devices): $devices->() returns the screens that follow the player; levels go to those that show it
sub start {
	my ($client, $devices) = @_;
	my $mac = $client->id;
	my $r = $RUN{$mac} ||= { since => 0, mac => $mac };
	$r->{devices} = $devices;
	$r->{client} = $client;
	return if $r->{busy} || $r->{timer};
	_poll($mac);
}

sub stop {
	my ($client) = @_;
	my $r = delete $RUN{ $client->id } or return;
	Slim::Utils::Timers::killTimers($r, \&_tick);
}

sub _tick {
	my ($r) = @_;
	$r->{timer} = 0;
	_poll($r->{mac}) if ($RUN{ $r->{mac} } // 0) == $r;
}

# next request; an $r that was stopped in the meantime (stop, new start) does not continue
sub _schedule {
	my ($r, $delay) = @_;
	return unless ($RUN{ $r->{mac} } // 0) == $r;
	$r->{timer} = 1;
	Slim::Utils::Timers::setTimer($r, Time::HiRes::time() + $delay, \&_tick);
}

sub _poll {
	my ($mac) = @_;
	my $r = $RUN{$mac} or return;
	my $c = config();
	my @devs = grep { $_->status eq 'showing' } $r->{devices}->();
	if (!$c || !@devs) {
		delete $RUN{$mac};
		return;
	}
	if (($r->{down_until} // 0) > time) {
		_schedule($r, 1);
		return;
	}
	$r->{busy} = 1;
	Slim::Networking::SimpleAsyncHTTP->new(
		sub {
			my $res = shift;
			$r->{busy} = 0;
			my $d = eval { $JSON->decode($res->content) } || {};
			my @f = ref $d->{frames} eq 'ARRAY' ? @{ $d->{frames} } : ();
			$r->{since} = $d->{seq} if defined $d->{seq};
			if (@f) {
				my $msg = { type => 'vu', fps => ($d->{fps} // 30) + 0, f => [ map { _frame($_) } @f ] };
				# oscilloscope / spectrum: extra data with each frame (x), oscilloscope thinned to SCOPE_PTS points
				if (grep { $_->{sp} || $_->{sc} } @f) {
					$msg->{x} = [ map { $_->{sp} ? { sp => $_->{sp} } : $_->{sc} ? { sc => _thin($_->{sc}) } : {} } @f ];
					$msg->{rate} = ($f[-1]{rate} // 0) + 0;
				}
				$_->send_vu($msg) for grep { $_->status eq 'showing' } $r->{devices}->();
			}
			_schedule($r, POLL);
		},
		sub {
			$r->{busy} = 0;
			$r->{down_until} = time + BACKOFF;
			main::INFOLOG && $log->is_info && $log->info("VU service not responding: $_[1]");
			_schedule($r, 1);
		},
		{ timeout => 2 },
	)->get("http://127.0.0.1:$c->{port}/levels?player=$mac&since=" . ($r->{since} // 0) . _mode($c->{tv}));
}

use constant SCOPE_PTS => 150;

sub _mode {
	my ($style) = @_;
	return $style eq 'scope' || $style eq 'spectrum' ? "&mode=$style" : '';
}

# [[L...], [R...]] -> SCOPE_PTS points per channel (less data over Cast)
sub _thin {
	my ($sc) = @_;
	return [ map {
		my $c = $_ || [];
		my $n = @$c;
		$n <= SCOPE_PTS ? $c : [ map { $c->[ int($_ * $n / SCOPE_PTS) ] } 0 .. SCOPE_PTS - 1 ];
	} @$sc[0, 1] ];
}

# service frame -> [peakL, peakR, rmsL, rmsR, t] in thousandths of full scale (0 when the player is not playing);
# t = service time (ms) when the levels were taken, the receiver uses it to keep a constant distance to the music
sub _frame {
	my ($f) = @_;
	my $t = ($f->{t} // 0) + 0;
	return [ 0, 0, 0, 0, $t ] unless $f->{on};
	return [ (map { int(($_ // 0) * 1000 + 0.5) } @{ $f->{p} || [] }[0, 1], @{ $f->{r} || [] }[0, 1]), $t ];
}

1;
