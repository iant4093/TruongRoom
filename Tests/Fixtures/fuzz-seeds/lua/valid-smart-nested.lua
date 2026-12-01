s = {
	{
		criteria = "rating",
		operation = ">=",
		value = 3,
	},
	{
		{
			criteria = "labelColor",
			operation = "==",
			value = 1,
		},
		combine = "union",
	},
	combine = "intersect",
}
