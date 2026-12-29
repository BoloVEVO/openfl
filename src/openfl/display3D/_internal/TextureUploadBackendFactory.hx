package openfl.display3D._internal;

#if (cpp && !cppia && haxe_ver >= 4.3)
import lime.ui.Window;
import openfl.display3D.Context3D;

/**
	Registers renderer-specific upload backends. Factories run on the render
	thread and return null for contexts they do not support. Each backend is
	responsible for making its own renderer context current when necessary.
	Register or remove factories on that thread before starting an upload.
**/
@:access(openfl.display3D.Context3D)
@:noCompletion class TextureUploadBackendFactory
{
	private static var __factories:Array<Context3D->Window->TextureUploadBackend> = [];

	public static function register(factory:Context3D->Window->TextureUploadBackend):Void
	{
		if (factory != null && __factories.indexOf(factory) == -1) __factories.unshift(factory);
	}

	public static function unregister(factory:Context3D->Window->TextureUploadBackend):Void
	{
		__factories.remove(factory);
	}

	public static function create(context:Context3D, window:Window):TextureUploadBackend
	{
		for (factory in __factories)
		{
			var backend = factory(context, window);
			if (backend != null) return backend;
		}

		#if ((windows || mac || linux) && !android && !ios && !tvos && !winrt && !rpi && lime_opengl && lime_cffi)
		if (context.__context.type == OPENGL) return GLTexUploadBackend.create(context, window);
		#end
		throw "No asynchronous texture upload backend is available for this renderer";
	}
}
#end
