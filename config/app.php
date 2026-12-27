<?php

use craft\helpers\App;
use craft\helpers\MailerHelper;
use craft\mail\transportadapters\Sendmail;
use modules\site\Module;

return [
	'id' => App::env('CRAFT_APP_ID'),
	'modules' => [
		'site' => modules\site\Module::class,
	],
	'bootstrap' => [
		'site',
	],
	'components' => [
		'projectConfig' => function () {
			$config = craft\helpers\App::projectConfigConfig();
			$config['writeYamlAutomatically'] = Craft::$app->config->general->devMode;
			return Craft::createObject($config);
		},
		'mailer' => function () {
			$config = App::mailerConfig();

			if (Craft::$app->getConfig()->getGeneral()->devMode) {
				$adapter = MailerHelper::createTransportAdapter(
					Sendmail::class,
					[
						'command' => App::env('DEV_EMAIL_SENDMAIL_COMMAND'),
					],
				);

				$config['transport'] = $adapter->defineTransport();
			}

			return Craft::createObject($config);
		},
		'cache' => function () {
			$config = App::cacheConfig();

			if (App::env('REDIS_HOSTNAME')) {
				$config = [
					'class' => yii\redis\Cache::class,
					'defaultDuration' => $config['defaultDuration'],
					'redis' => [
						'class' => yii\redis\Connection::class,
						'hostname' => App::env('REDIS_HOSTNAME'),
						'port' => App::env('REDIS_PORT') ?: 6379,
						'password' => App::env('REDIS_PASSWORD') ?: null,
						'database' => 0,
					],
				];
			}

			return Craft::createObject($config);
		},
		'session' => function () {
			$config = App::sessionConfig();

			if (App::env('REDIS_HOSTNAME')) {
				$config['class'] = yii\redis\Session::class;
				$config['redis'] = [
					'class' => yii\redis\Connection::class,
					'hostname' => App::env('REDIS_HOSTNAME'),
					'port' => App::env('REDIS_PORT') ?: 6379,
					'password' => App::env('REDIS_PASSWORD') ?: null,
					'database' => 1,
				];
			}

			return Craft::createObject($config);
		},
		'queue' => function () {
			$config = [
				'class' => craft\queue\Queue::class,
				'channel' => 'queue',
			];

			if (App::env('REDIS_HOSTNAME')) {
				$config['proxyQueue'] = [
					'class' => yii\queue\redis\Queue::class,
					'redis' => [
						'class' => yii\redis\Connection::class,
						'hostname' => App::env('REDIS_HOSTNAME'),
						'port' => App::env('REDIS_PORT') ?: 6379,
						'password' => App::env('REDIS_PASSWORD') ?: null,
						'database' => 2,
					],
				];
			}

			return Craft::createObject($config);
		},
		'deprecator' => function () {
			return Craft::createObject([
				'class' => craft\services\Deprecator::class,
				'throwExceptions' => Craft::$app->config->general->devMode,
			]);
		},
		'security' => [
			'sensitiveKeywords' => [
				'private',
				'secret',
				'key',
				'token',
				'password',
				'auth',
				'jwt',
				'otp',
			],
		],
		'gc' => [
			'probability' => 0,
		],
		'log' => [
			'traceLevel' => 10,
		],
	],
];
