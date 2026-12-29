package openfl.display3D._internal;

#if (cpp && !cppia && haxe_ver >= 4.3)
import lime.graphics.Image;
import openfl.display.BitmapData;

/**
	Renderer-specific operations used by the asynchronous upload queue. These
	methods run on the render thread. The backend decides how to make progress:
	it may request worker tasks, wait for its own asynchronous work, or complete
	without using a worker. Progress checks must not block the render thread.
**/
@:noCompletion interface TextureUploadBackend
{
	public function prepare(bitmap:BitmapData, image:Image):TextureUploadHandle;
	public function advance(bitmap:BitmapData, image:Image, handle:TextureUploadHandle, finishedTask:TextureUploadTask):TextureUploadStep;
	public function complete(bitmap:BitmapData, image:Image, handle:TextureUploadHandle):Void;
	public function cancel(handle:TextureUploadHandle, contextAvailable:Bool):Void;
	public function dispose(contextAvailable:Bool):Void;
}

@:noCompletion enum TextureUploadStep
{
	WAIT;
	WORK(task:TextureUploadTask);
	COMPLETE;
}

@:noCompletion interface TextureUploadTask
{
	public function execute():Void;
	public function cancelAndWait():Void;
}

@:noCompletion interface TextureUploadHandle {}

@:noCompletion class TextureUploadBackendError extends haxe.Exception
{
	public var fatal(default, null):Bool;
	public var fallback(default, null):Void->TextureUploadBackend;

	public function new(message:String, fatal:Bool, fallback:Void->TextureUploadBackend = null)
	{
		super(message);
		this.fatal = fatal;
		this.fallback = fallback;
	}
}
#end
