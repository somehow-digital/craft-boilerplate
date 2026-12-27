<?php

use craft\config\GeneralConfig;
use craft\helpers\App;

return GeneralConfig::create()
	->aliases([
		'@webroot' => dirname(__DIR__) . '/web',
	])
	->disabledPlugins(App::env('CRAFT_ENVIRONMENT') === 'preview' ? ['imgproxy'] : null)
;
