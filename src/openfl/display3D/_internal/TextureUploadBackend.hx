package openfl.display3D._internal;

#if (cpp && lime_threads && !cppia && haxe_ver >= 4.3)
import lime.graphics.Image;
import openfl.display.BitmapData;

/**
	Renderer-specific operations used by the asynchronous upload queue.
	The queue calls prepare, isReady, complete, cancel and dispose on the render thread.
	It calls upload on a worker, one upload at a time. Prepare returns a non-null
	opaque handle for the job; it can defer resource creation to upload. Complete
	takes ownership of a successful upload and attaches it to the supplied bitmap.
	The backend must handle any synchronization needed before that bitmap is used.
	Cancel also runs when the render context has been lost; in that case its
	contextAvailable argument is false. Cancel and dispose must not throw.
**/
@:noCompletion interface TextureUploadBackend
{
	public function prepare(bitmap:BitmapData, image:Image):TextureUploadHandle;
	public function upload(image:Image, handle:TextureUploadHandle):Void;
	/**
		Called after upload() returns on the worker. Return false to defer completion
		until another frame; this must not wait. Backends whose GPU work is already
		complete when upload() returns can simply return true.
	**/
	public function isReady(handle:TextureUploadHandle):Bool;
	public function complete(bitmap:BitmapData, image:Image, handle:TextureUploadHandle):Void;
	public function cancel(handle:TextureUploadHandle, contextAvailable:Bool):Void;
	public function dispose():Void;
}

/** Opaque renderer-owned state for one queued texture upload. **/
@:noCompletion interface TextureUploadHandle {}

/** Signals that the backend cannot safely process further uploads. **/
@:noCompletion class TextureUploadBackendError extends haxe.Exception
{
	public var fatal(default, null):Bool;

	public function new(message:String, fatal:Bool)
	{
		super(message);
		this.fatal = fatal;
	}
}
#end
