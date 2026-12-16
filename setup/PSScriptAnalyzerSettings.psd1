# PSScriptAnalyzer settings for the setup script (#33): Invoke-ScriptAnalyzer -Path setup -Recurse -Settings setup/PSScriptAnalyzerSettings.psd1
@{
	Severity     = @( 'Error', 'Warning', 'Information' )
	ExcludeRules = @(
		# An interactive script: what it prints is for the person running it, not output to pipe on
		'PSAvoidUsingWriteHost'
		# Its functions are internal steps of one interactive run, which asks before it changes anything that
		# matters (deleting, switching a keyed proxy); -WhatIf on each step would add nothing
		'PSUseShouldProcessForStateChangingFunctions'
	)
}
