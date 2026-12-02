#!/usr/bin/perl
# VU meter on the TV: settings from the VUMeter plugin, list of local players, level format, sending to a screen.
use strict;
use warnings;
use Test::More;

my (@http, $http_ok);
BEGIN {
	package main;
	no strict 'refs';
	*{'main::INFOLOG'} = sub () { 0 } unless defined &main::INFOLOG;
	for my $m (qw(Slim::Networking::Select Slim::Networking::SimpleAsyncHTTP Slim::Utils::Log Slim::Utils::Timers)) {
		(my $f = "$m.pm") =~ s{::}{/}g;
		$INC{$f} = __FILE__;
		*{"${m}::import"} = sub {};
	}
	*{'Plugins::CastNowPlaying::VU::logger'} = *{'Plugins::CastNowPlaying::Device::logger'} = sub { bless {}, 'StubLog' };
	*{'StubLog::is_info'} = sub { 0 };
	*{'StubLog::info'} = *{'StubLog::warn'} = sub {};
	# SimpleAsyncHTTP: the request is remembered, the response is whatever the test puts in $http_ok
	*{'Slim::Networking::SimpleAsyncHTTP::new'} = sub { my ($c, $ok, $err) = @_; bless { ok => $ok, err => $err }, $c };
	*{'Slim::Networking::SimpleAsyncHTTP::get'} = sub {
		my ($s, $url) = @_;
		push @http, $url;
		defined $http_ok ? $s->{ok}->(bless { c => $http_ok }, 'StubRes') : $s->{err}->($s, 'down');
	};
	*{'StubRes::content'} = sub { $_[0]{c} };
	*{'Slim::Utils::Timers::setTimer'} = sub {};
	*{'Slim::Utils::Timers::killTimers'} = sub {};
}

use Plugins::CastNowPlaying::Device;
use Plugins::CastNowPlaying::VU;

# without the VUMeter plugin there is no VU
is(Plugins::CastNowPlaying::VU::config(), undef, 'without the VUMeter plugin: off');
is(Plugins::CastNowPlaying::VU::info('aa:bb'), undef, 'without the VUMeter plugin: no info');
is(scalar @http, 0, 'without the VUMeter plugin: the service is not asked');

my $cfg = { tv => 'needles', ref => -14, tvDelay => 0, port => 9095 };
{ no strict 'refs'; *{'Plugins::VUMeter::Plugin::config'} = sub { $cfg }; }

$http_ok = '[{"id":"02:7D:F7:86:EE:BB","running":true}]';
# (the stub answers right away, so the list is there already after the first call)
is_deeply(Plugins::CastNowPlaying::VU::info('02:7d:f7:86:ee:bb'), { style => 'needles', ref => -14, delay => 0 }, 'local player: info for the receiver');
$cfg->{ref} = 'auto';
is(Plugins::CastNowPlaying::VU::info('02:7d:f7:86:ee:bb')->{ref}, 'auto', 'reference level auto goes to the receiver as text');
$cfg->{ref} = -14;
like($http[0], qr{^http://127\.0\.0\.1:9095/players$}, 'list of players from the service');
is(Plugins::CastNowPlaying::VU::info('aa:aa:aa:aa:aa:aa'), undef, 'player the service does not see: no VU');
$cfg->{tv} = 'off';
is(Plugins::CastNowPlaying::VU::info('02:7d:f7:86:ee:bb'), undef, 'VU for the TV off');
$cfg->{tv} = 'bars';

is_deeply(Plugins::CastNowPlaying::VU::_frame({ t => 1700000000123, p => [0.5, 0.25], r => [0.1234, 0.0006], on => 1 }), [500, 250, 123, 1, 1700000000123], 'frame -> thousandths + time');
is_deeply(Plugins::CastNowPlaying::VU::_frame({ t => 5, p => [0.5, 0.5], r => [0.1, 0.1], on => 0 }), [0, 0, 0, 0, 5], 'player not playing: zeros');

is(Plugins::CastNowPlaying::VU::_mode('spectrum'), '&mode=spectrum', 'spectrum is requested from the service');
is(Plugins::CastNowPlaying::VU::_mode('needles'), '', 'needles: no extra data');
my $thin = Plugins::CastNowPlaying::VU::_thin([[0 .. 199], [map { -$_ } 0 .. 199]]);
is(scalar @{ $thin->[0] }, 150, 'oscilloscope thinned to 150 points');
is($thin->[1][149], -198, 'thinning takes points evenly');

# sending: only to a screen that shows the player, and not when sending got stuck
my @sent;
{
	no warnings 'redefine';
	*Plugins::CastNowPlaying::Device::_send = sub { my ($self, $dst, $ns, $p) = @_; push @sent, [$dst, $p->{type}] };
}
my $d = Plugins::CastNowPlaying::Device->new(id => 'x', name => 'Box');
$d->send_vu({ type => 'vu', f => [] });
is(scalar @sent, 0, 'screen not connected: nothing');
@$d{qw(state transport status)} = ('up', 't1', 'showing');
$d->send_vu({ type => 'vu', f => [] });
is_deeply(\@sent, [['t1', 'vu']], 'connected screen gets the levels');
$d->{wbuf} = 'x' x 40000;
$d->send_vu({ type => 'vu', f => [] });
is(scalar @sent, 1, 'stuck sending: levels are skipped');
$d->{wbuf} = '';

# loop: a request for new levels sends them to the screen
@http = ();
$http_ok = '{"seq":42,"fps":30,"frames":[{"p":[0.5,0.5],"r":[0.2,0.2],"on":1}]}';
my $client = bless { id => '02:7d:f7:86:ee:bb' }, 'StubClient';
{ no strict 'refs'; *{'StubClient::id'} = sub { $_[0]{id} }; }
@sent = ();
Plugins::CastNowPlaying::VU::start($client, sub { ($d) });
like($http[0], qr{/levels\?player=02:7d:f7:86:ee:bb&since=0$}, 'request for levels');
is_deeply(\@sent, [['t1', 'vu']], 'levels sent to the screen');
Plugins::CastNowPlaying::VU::stop($client);

done_testing;
