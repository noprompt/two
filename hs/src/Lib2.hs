{-# LANGUAGE FlexibleContexts #-}
{-# LANGUAGE GADTs #-}
{-# LANGUAGE GeneralizedNewtypeDeriving #-}
{-# LANGUAGE InstanceSigs #-}
{-# OPTIONS_GHC -Wno-unused-top-binds #-}
module Lib2 () where
import Control.Applicative (Alternative ((<|>), empty), (<**>))
import qualified Data.List as List
import qualified Data.Sequence as Sequence
import Data.Sequence (Seq (..))
import qualified Text.Parsec as P
import Data.Functor (($>))
import qualified Data.Functor.Identity

data Object where
    OInt :: Int -> Object
    OSeq :: Seq Object -> Object
    deriving (Eq, Show)


data Pattern where
    -- !x
    PMut :: String -> Pattern
    -- 1
    PObj :: Object -> Pattern
    -- [...]
    PSeq :: Seq Pattern -> Pattern
    -- ?x
    PVar :: String -> Pattern
    -- p . p
    PCat :: Pattern -> Pattern -> Pattern
    -- %x
    -- PRef :: String -> Pattern
    deriving (Eq, Show)


data Control a where
    -- a b ...
    C_ALL :: Control a -> Control a -> Control a
    -- a | b | ...
    C_ANY :: Control a -> Control a -> Control a
    -- foo { ... }
    C_DEF :: String -> Control a -> Control a
    -- exe foo
    C_EXE :: String -> Control a
    -- get p
    C_GET :: Pattern -> Control a
    -- { ... }
    C_NEW :: Control a -> Control a
    -- nop p
    C_NOP :: Pattern -> Control a
    -- a ; b
    C_ONE :: Control a -> Control a -> Control a
    -- set p
    C_SET :: Pattern -> Control a
    -- req foo
    C_REQ :: String -> Control a
    -- %x p
    -- C_REF :: String -> Pattern -> Control a
    deriving (Eq, Show)


class StateM a where
    getDef :: String -> a -> Maybe (Control Pattern)
    setDef :: String -> Control Pattern -> a -> a
    getObj :: a -> Object
    setObj :: Object -> a -> a
    getVar :: String -> a -> Maybe Object
    setVar :: String -> Object -> a -> a
    newEnv :: a -> a
    oldEnv :: a -> a


class Partitioned f where
    partitions :: f a -> f (f a, f a)

class Searchable f where
    search :: (a -> f a) -> f a -> f a

class Mixed f where
    mix :: f a -> f a -> f a
    
instance Mixed [] where
    mix :: [a] -> [a] -> [a]
    mix xs [] = xs
    mix [] ys = ys
    mix (x:xs) (y:ys) = x : y : mix xs ys

instance Mixed Seq where
    mix :: Seq a -> Seq a -> Seq a
    mix xs Empty = xs
    mix Empty ys = ys
    mix (x:<|xs) (y:<|ys) = x :<| y :<| mix xs ys

instance Searchable [] where
    search :: (a -> [a]) -> [a] -> [a]
    search f xs = xs >>= f

-- Implementation

type Bindings = [(String, Object)]

type Vocabulary = [(String, Control Pattern)]

newtype State = State (Object, [Bindings], [Vocabulary])
    deriving (Show)

instance StateM State where
    getDef :: String -> State -> Maybe (Control Pattern)
    getDef s (State (_, _, v:_)) = lookup s v
    getDef _ (State (_, _, _)) = Nothing

    setDef :: String -> Control Pattern -> State -> State
    setDef s c (State (o, bs, v:vs)) = State (o, bs, ((s, c):v):vs)
    setDef s c (State (o, bs, _)) = State (o, bs, [[(s, c)]])

    getObj :: State -> Object
    getObj (State (o, _, _)) = o

    setObj :: Object -> State -> State
    setObj o (State (_, bs, vs)) = State (o, bs, vs)

    getVar :: String -> State -> Maybe Object
    getVar v (State (_, bs:_, _)) = lookup v bs
    getVar _ _ =  Nothing

    setVar :: String -> Object -> State -> State
    setVar v x (State (o, b:bs, vs)) = State (o, ((v, x):b):bs, vs)
    setVar v x (State (o, _, vs)) = State (o, [[(v, x)]], vs)

    newEnv :: State -> State
    newEnv (State (o, bs, vs)) = State (o, []:bs, []:vs)

    oldEnv :: State -> State
    oldEnv (State (o, _:bs, _:vs)) = State (o, bs, vs)
    oldEnv s = s


instance Partitioned [] where
    partitions :: [a] -> [([a], [a])]
    partitions xs = zip (List.inits xs) (List.tails xs)


instance Partitioned Seq where
    partitions :: Seq a -> Seq (Seq a, Seq a)
    partitions xs = Sequence.zip (Sequence.inits xs) (Sequence.tails xs)


-- Depth First Find

newtype DFF a = DFF (Either String a)
    deriving (Alternative, Functor, Semigroup, Show)

instance Applicative DFF where
    pure :: a -> DFF a
    pure = DFF . Right

    (<*>) :: DFF (a -> b) -> DFF a -> DFF b
    DFF (Right f) <*> DFF (Right a) = DFF (Right (f a))
    DFF (Left e) <*> _ = DFF (Left e)
    _ <*> DFF (Left e) = DFF (Left e)

instance Monad DFF where
    return :: a -> DFF a
    return = pure

    (>>=) :: DFF a -> (a -> DFF b) -> DFF b
    DFF (Right a) >>= f = f a
    DFF (Left e) >>= _ = DFF (Left e)

instance MonadFail DFF where
    fail :: String -> DFF a
    fail = DFF . Left

instance Monoid (DFF a) where
    mempty :: DFF a
    mempty = DFF (Left "mempty")

-- Depth First Search

newtype DFS a = DFS [a]
    deriving (Applicative, Functor, Monad, Monoid, Semigroup, Show)

instance Alternative DFS where
    empty :: DFS a
    empty = DFS []

    (<|>) :: DFS a -> DFS a -> DFS a
    DFS [] <|> DFS xs = DFS xs
    DFS xs <|> _ = DFS xs

instance MonadFail DFS where
    fail :: String -> DFS a
    fail _ = DFS []

emptyDFF :: a -> DFF a
emptyDFF = pure

emptyDFS :: a -> DFS a
emptyDFS = pure

-- Evaluation

evalGet :: (Show a, StateM a, MonadFail m) => Pattern -> m a -> m a
evalGet (PMut var) m = do
    state <- m
    case getVar var state of
        Just obj -> setObj obj <$> m
        Nothing -> fail $ "Variable " ++ var ++ " not found"
evalGet (PObj obj) m = setObj obj <$> m
evalGet (PSeq xs) m = case xs of
    Empty -> setObj (OSeq Empty) <$> m
    (phead :<| ptail) -> do
        state1 <- evalGet phead m
        let ohead = getObj state1
        state2 <- evalGet (PSeq ptail) (pure state1)
        case getObj state2 of
            (OSeq otail) ->
                return $ setObj (OSeq (ohead :<| otail)) state2
            _ -> fail "Object mismatch"
evalGet (PVar var) m = do
    state <- m
    case getVar var state of
        Just obj -> setObj obj <$> m
        Nothing -> fail $ "Variable " ++ var ++ " not found"
evalGet (PCat pXs pYs) m = do
    state1 <- evalGet pXs m
    case getObj state1 of
        OSeq oXs -> do
            state2 <- evalGet pYs (pure state1)
            case getObj state2 of
                OSeq oYs -> return $ setObj (OSeq (oXs <> oYs)) state2
                _ -> fail "Object mismatch"
        _ -> fail "Object mismatch"

evalSet :: (Monoid (m a), Show a, StateM a, MonadFail m) => Pattern -> m a -> m a
evalSet (PMut var) m = do
    state <- m
    return $ setVar var (getObj state) state
evalSet (PObj obj) m = do
    state <- m
    if getObj state == obj
        then return state
        else fail $ "Object mismatch (object)" ++ show state
evalSet (PSeq xs) m = case xs of
    Empty -> do
        state <- m
        case getObj state of
            (OSeq Empty) -> return state
            _ -> fail "Object mismatch (empty sequence)"
    (phead :<| ptail) -> do
        state <- m
        let obj = getObj state
        case obj of
            (OSeq (ohead :<| otail)) ->
                setObj obj <$> evalSet (PSeq ptail) (setObj (OSeq otail) <$> evalSet phead (pure $ setObj ohead state))
            _ -> fail "Object mismatch (non-empty sequence)"
evalSet (PVar var) m = do
    state <- m
    let x = getObj state
    case getVar var state of
        Just y ->
            if x == y
                then return state
                else fail "Object mismatch (variable)"
        Nothing ->
            return $ setVar var x state
evalSet (PCat pXs pYs) m = do
    state <- m
    let x = getObj state
    case x of
        (OSeq oXs) ->
            setObj x <$> foldMap (processPartition state) (partitions oXs)
        _ -> fail "Object mismatch (concatenation)"
    where
        processPartition state (a, b) =
            evalSet pYs $ setObj (OSeq b) <$> evalSet pXs (pure $ setObj (OSeq a) state)

eval :: (Show a, StateM a, MonadFail m, Alternative m, Monoid (m a)) => Control Pattern -> m a -> m a
eval (C_ALL a b) m = eval b $ eval a m
eval (C_ANY a b) m = eval a m <> eval b m
eval (C_DEF s b) m = setDef s b <$> m
eval (C_EXE s) m = do
    state <- m
    case getDef s state of
        Just c -> eval c (pure state)
        Nothing -> fail $ "Definition " ++ s ++ " not found"
eval (C_GET p) m = evalGet p m
eval (C_NEW a) m = oldEnv <$> eval a (newEnv <$> m)
eval (C_NOP _) m = m
eval (C_ONE a b) m = eval a m <|> eval b m
eval (C_REQ _) _ = undefined
eval (C_SET p) m = evalSet p m

-- Parser

logic :: P.Parsec String () (Control Pattern)
logic = P.try (conjunction <**> (P.spaces *> disjunctionOp <* P.spaces) <*> logic) <|> conjunction
    where
        conjunction = P.try (control <**> conjunctionOp <*> conjunction) <|> control
        conjunctionOp = P.many1 P.space $> C_ALL
        disjunctionOp = (P.char '|' >> return C_ANY) <|> (P.char ';' >> return C_ONE)

control :: P.Parsec String () (Control Pattern)
control =
    P.choice
        [ exeControl
        , patternControl
        , reqControl
        , defControl
        , blockControl
        ]

blockControl :: P.Parsec String () (Control Pattern)
blockControl = roundBlock <|> curlyBlock

roundBlock :: P.Parsec String () (Control Pattern)
roundBlock = logic `delimitedBy` ('(', ')')

curlyBlock :: P.Parsec String () (Control Pattern)
curlyBlock = C_NEW <$> logic `delimitedBy` ('{', '}')

defControl :: P.Parsec String () (Control Pattern)
defControl = C_DEF <$> name <*> (spaces1 >> curlyBlock)

exeControl :: P.Parsec String () (Control Pattern)
exeControl = (P.string "exe" >> spaces1 >> return C_EXE) <*>  name

reqControl :: P.Parsec String () (Control Pattern)
reqControl = (P.string "req" >> spaces1 >> return C_REQ) <*> name

patternControl :: P.Parsec String () (Control Pattern)
patternControl =
    P.choice
        [ patternControl' C_GET "get"
        , patternControl' C_SET "set"
        , patternControl' C_NOP "nop"
        ]
    where
        patternControl' f word = f <$> (P.string word *> spaces1 *> patternForm)
        patternForm = pCat <|> patternForm'
        patternForm' =
            P.choice
                [ PMut <$> (P.char '!' *> name)
                , PVar <$> (P.char '?' *> name)
                , PObj . OInt . read <$> P.many1 P.digit
                , PSeq . Sequence.fromList <$> (elements `delimitedBy` ('[', ']')) ]
        pCat = P.try (patternForm' <**> (P.spaces *> pCatOp <* P.spaces) <*> patternForm) <|> patternForm'
        pCatOp = P.char '.' >> return PCat
        elements = P.sepBy patternForm (P.spaces *> P.char ',' *> P.spaces)

spaces1 :: P.ParsecT String u Data.Functor.Identity.Identity ()
spaces1 = P.skipMany1 P.space

delimitedBy :: P.Stream s m Char => P.ParsecT s u m a -> (Char, Char) -> P.ParsecT s u m a
p `delimitedBy` (c1, c2) = P.char c1 *> P.spaces *> p <* P.spaces <* P.char c2

name :: P.Parsec String () String
name =  P.many1 $ P.choice [ P.alphaNum ,  P.oneOf "_-" ]

parse :: P.Stream s Data.Functor.Identity.Identity t => P.Parsec s () a -> s -> Either P.ParseError a
parse rule = P.parse rule "(source)"

-- Parse + Eval

evalString :: (Show a, StateM a, MonadFail m, Alternative m, Monoid (m a)) => String -> m a -> m a
evalString text m =
    case parse logic text of
        Right c ->
            eval c m
        Left parseError ->
            fail . show $ parseError